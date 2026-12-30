import AppKit
import ZNotesCore

extension NSPasteboard.PasteboardType {
    /// A file or folder dragged out of the tree, by the path it has there: what is dropped back is moved, not copied.
    static let znTreePath = NSPasteboard.PasteboardType("dev.znotes.tree-path")
}

/// The folder tree of one window: shows `TreeModel` in an outline view, reads the folders through `FolderMonitor`.
final class FolderTree: NSObject {
    /// A row of the outline. The object stays the same while the row is in the tree.
    final class Node {
        fileprivate(set) var key: String
        fileprivate(set) var row: TreeModel.Row?
        fileprivate(set) var children: [Node] = []

        fileprivate init(_ row: TreeModel.Row?) {
            self.row = row
            key = row?.key ?? FilePath.root
        }

        var entry: (path: String, file: FileEntry, state: TreeModel.OpenState)? {
            if case .entry(let path, let file, let state)? = row { return (path, file, state) }
            return nil
        }
        var folder: String? { entry.flatMap { $0.file.kind == .folder ? $0.path : nil } }
    }

    let model: TreeModel
    let monitor: FolderMonitor
    let outline = TreeOutlineView()
    let view: TreePanelView
    private let root = Node(nil)
    private(set) var isRunning = false
    /// A folder just gone to: its contents are still being read and will need room under it.
    private var showWhenRead: String?
    /// The tree is on its way to a file that is open in a tab.
    private var goesToOpenFile = false
    /// The tree went to an open file before it was known here as open: its real path is asked for in the background.
    /// Then the file goes up to the open ones, maybe on another page, and the tree goes after it.
    private var openFileToFollow: String?
    /// The last going to a file because it was edited: the path of the tab and, once there, the selected row.
    private var followedEdit: (path: String, arrived: Bool, selected: String?)?
    /// The name of a row is being changed: until then the rows stay as they are.
    var rename: TreeRename?
    /// Folders whose rows wait for it.
    private var putOff: (folders: Set<String>, all: Bool)?
    /// The outline follows the model: what it reports is not done by the user.
    private var isSyncing = false
    /// The folder the user worked with last: a new file is offered to be saved there. Not in the session.
    private(set) var currentFolder: String?
    /// `currentFolder` as it was before a collapse, which also changes the selection.
    private var folderBeforeCollapse: String?

    /// Files to open, in the order of the tree.
    var onOpen: (([String]) -> Void)?
    /// Esc: back to the text.
    var onLeave: (() -> Void)?
    var onShowCurrent: (() -> Void)?
    /// Something the session keeps changed.
    var onChange: (() -> Void)?
    /// The paths have a character a shell cannot be given.
    var onPathsRejected: (() -> Void)?
    /// Chosen in the view menu.
    var onSort: ((TreeSort) -> Void)?
    var onToggleColumn: ((TreeColumn) -> Void)?
    /// These folders are to be added (true) or removed.
    var onFavorite: (([String], Bool) -> Void)?
    var isFavorite: ((String) -> Bool)?
    /// A path and its new name; the answer is the reason why it was not renamed.
    var onRename: ((String, String, @escaping (String?) -> Void) -> Void)?
    /// Files of the tree are to be cut (true) or copied.
    var onCopyFiles: (([String], Bool) -> Void)?
    var canPaste: (() -> Bool)?
    /// The files go to this folder.
    var onPaste: ((String) -> Void)?
    /// May files be moved now?
    var canDrop: (() -> Bool)?
    /// Files of a tree are dropped on a folder of this one.
    var onDrop: (([String], String) -> Void)?
    /// The drag over the tree now, and its files. Nil: it has something that cannot be moved.
    private var dragged: (number: Int, files: [String]?)?
    /// Paths of the files that were cut and not pasted yet.
    private var cut = Set<String>()
    /// The old name and the reason, when the field is not there any more to show it.
    var onRenameFailed: ((String, String) -> Void)?

    /// The chosen columns; `shownColumns` are those there is room for.
    private var columns: [TreeColumn] = []
    private(set) var shownColumns: [TreeColumn] = []
    private var dates = TreeDateFormat.system
    private var timer: Timer?
    /// Dates and sizes are checked only while znotes is the active application.
    var isActive: () -> Bool = { NSApp.isActive }
    /// Under 2 s: a change is on the screen not later than that, with the time of the question.
    static let checkInterval: TimeInterval = 1.5
    private let availability = FolderAvailability()
    let finder = FinderMenu()

    init(expanded: [String], showsHidden: Bool, pageSize: Int, monitor: FolderMonitor = FolderMonitor()) {
        model = TreeModel(expanded: expanded, showsHidden: showsHidden, pageSize: pageSize)
        self.monitor = monitor
        view = TreePanelView(outline: outline)
        super.init()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        // Otherwise the column is as wide as the longest name, and the end of the names is behind the edge of the panel.
        outline.autoresizesOutlineColumn = false
        outline.headerView = nil
        outline.style = .fullWidth
        outline.rowHeight = 21
        outline.intercellSpacing = NSSize(width: 4, height: 1)
        outline.indentationPerLevel = 13
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.allowsMultipleSelection = true
        outline.autosaveExpandedItems = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked(_:))
        outline.action = #selector(clicked(_:))
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        // The text and the terminal take a copy, a folder of a tree moves.
        outline.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        outline.registerForDraggedTypes([.znTreePath])
        outline.setAccessibilityLabel(L("Дерево папок", "Folder Tree"))
        finder.entries = { [weak self] in self?.entriesForMenu.compactMap(\.entry).map { ($0.path, $0.file.kind) } ?? [] }
        setUpFinderMenu()
        outline.menu = makeMenu()
        outline.onLeave = { [weak self] in self?.onLeave?() }
        outline.onOpenSelection = { [weak self] in self.map { $0.open($0.entries(at: $0.outline.selectedRowIndexes)) } }
        outline.onRename = { [weak self] in self?.startRenaming() }
        outline.onTurnSelected = { [weak self] in self?.turnSelectedPager($0) ?? false }
        outline.onSelectAll = { [weak self] in self?.selectAllEntries() }
        outline.canDo = { [weak self] command in self.map { $0.canDo(command, $0.selectedEntries) } ?? false }
        outline.onFileCommand = { [weak self] command in self.map { $0.perform(command, $0.selectedEntries) } }
        outline.hasMenu = { [weak self] in self?.node(at: $0)?.entry != nil }
        view.viewOptions.target = self
        view.viewOptions.action = #selector(showViewOptions(_:))
        view.onLayout = { [weak self] in
            self?.updateColumns()
            self?.rename?.placeReason()
        }
        view.favorites.onOpen = { [weak self] path in
            guard let self else { return }
            self.reveal(path, expandsLast: true)
            self.view.window?.makeFirstResponder(self.outline)
        }
        view.favorites.onRemove = { [weak self] in self?.onFavorite?([$0], false) }
        view.favorites.onCopyPath = { [weak self] in self?.copyPaths([$0]) }
        availability.onChange = { [weak self] in
            if let self { self.view.favorites.setAvailable(self.availability.isAvailable) }
        }
        monitor.onStats = { [weak self] folder, stats in
            if let self, self.model.update(stats, in: folder) { self.sync([folder]) }
        }
        outline.onUserEvent = { [weak self] in
            self?.model.cancelReveal()
            self?.showWhenRead = nil
            self?.openFileToFollow = nil
        }
        view.showCurrent.target = self
        view.showCurrent.action = #selector(showCurrentClicked(_:))
        monitor.onListing = { [weak self] in self?.received($0) }
        monitor.onSlow = { [weak self] folder in
            if let self, self.model.setSlow(folder) { self.sync([folder]) }
        }
    }

    // MARK: Life

    /// The tree is on the screen: its folders are read and watched.
    func start() {
        guard !isRunning else { return }
        isRunning = true
        sync()
        monitor.show(model.shownFolders)
        availability.check(view.favorites.items.map(\.path))
        let timer = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// What no folder watch tells: dates and sizes of files, and whether the favorite folders are there.
    private func check() {
        availability.check(view.favorites.items.map(\.path))
        if isActive() { checkStats() }
    }

    private func checkStats() {
        guard isRunning, model.usesStats else { return }
        var wanted: [String: [FileEntry]] = [:]
        // The order is of the whole folder, also of the files on other pages or out of sight.
        let wholeFolders = model.sort != .name
        if wholeFolders {
            for folder in model.shownFolders { wanted[folder] = model.listing(of: folder)?.files }
        }
        if !columns.isEmpty {
            let visible = outline.rows(in: outline.visibleRect)
            for row in visible.location..<NSMaxRange(visible) {
                guard let entry = node(at: row)?.entry, !wholeFolders || entry.file.kind == .folder else { continue }
                wanted[FilePath.parent(entry.path), default: []].append(entry.file)
            }
        }
        for (folder, entries) in wanted { monitor.check(folder, entries) }
    }

    func setFavorites(_ paths: [String]) {
        view.favorites.show(paths)
        view.favorites.setAvailable(availability.isAvailable)
        if isRunning { availability.check(paths) }
    }

    /// Nothing is read any more.
    func stop() {
        guard isRunning else { return }
        rename?.leave()
        isRunning = false
        timer?.invalidate()
        timer = nil
        model.cancelReveal()
        monitor.stop()
    }

    /// The user is back in znotes: folders that are not watched may have changed.
    func refresh() { if isRunning { monitor.refresh() } }

    func apply(showsHidden: Bool, pageSize: Int, sort: TreeSort = .name, columns: [TreeColumn] = [],
               dates: TreeDateFormat = .system) {
        let datesChanged = self.dates != dates
        let viewChanged = self.columns != columns || model.sort != sort
        guard model.showsHidden != showsHidden || model.pageSize != pageSize || viewChanged || datesChanged else { return }
        rename?.leave()
        model.showsHidden = showsHidden
        model.pageSize = pageSize
        model.sort = sort
        self.columns = columns
        self.dates = dates
        model.columns = Set(columns)
        folderSetChanged()
        updateColumns(redraw: datesChanged)
        // What is known may be as old as the reading of the folder.
        if viewChanged { checkStats() }
    }

    // MARK: Columns

    /// Columns go from the right while a name would have less than `TreeColumns.minNameWidth`. The same ones in all
    /// rows, so that they stay under each other: the most indented row decides.
    private func updateColumns(redraw: Bool = false) {
        var indented: (level: Int, row: Int)?
        if !columns.isEmpty {
            for row in 0..<outline.numberOfRows where node(at: row)?.entry != nil {
                let level = outline.level(forRow: row)
                if level > indented?.level ?? -1 { indented = (level, row) }
            }
        }
        let cell = indented.map { outline.frameOfCell(atColumn: 0, row: $0.row) }
        let shown = cell.map { TreeColumns.fitting(columns, dates, cellWidth: $0.width) } ?? []
        view.header.show(shown, dates, right: cell?.maxX ?? 0)
        guard shown != shownColumns || redraw else { return }
        shownColumns = shown
        // With the entry of now: a date or a size that changed while its column was not shown has not reached the view.
        outline.enumerateAvailableRowViews { view, row in
            guard let cell = view.view(atColumn: 0) as? TreeEntryView, let entry = node(at: row)?.entry else { return }
            cell.dates = dates
            cell.columns = shown
            cell.show(entry.file, path: entry.path, state: entry.state, isCut: cut.contains(entry.path))
        }
    }

    func setCut(_ paths: Set<String>) {
        guard paths != cut else { return }
        cut = paths
        outline.enumerateAvailableRowViews { view, row in
            guard let cell = view.view(atColumn: 0) as? TreeEntryView, let entry = node(at: row)?.entry else { return }
            cell.show(entry.file, path: entry.path, state: entry.state, isCut: cut.contains(entry.path))
        }
    }

    /// Real path → has unsaved changes.
    func setOpen(_ files: [String: Bool]) {
        let changed = model.setOpen(files)
        guard !changed.isEmpty, isRunning else { return }
        // Only while the user has not chosen anything else.
        let followed = openFileToFollow.flatMap {
            rename == nil && changed.contains(FilePath.parent($0)) && keys(at: outline.selectedRowIndexes) == [$0] ? $0 : nil
        }
        sync(Set(changed))
        if let followed { reveal(followed, isOpenFile: true) }
    }

    private func received(_ listing: DirectoryListing) {
        let changed = model.setListing(listing)
        if model.isRevealing { advance(model.continueReveal()); return }
        guard changed else { return }
        forgetMissedEdit(under: listing.path)
        sync([listing.path])
        if showWhenRead == listing.path {
            showWhenRead = nil
            if let row = row(of: listing.path) { show(row) }
        }
        // A folder may be gone, or be there again.
        monitor.show(model.shownFolders)
    }

    /// The edited file was not there to be selected, and something came or went on its way: the next edit looks again.
    private func forgetMissedEdit(under folder: String) {
        guard let last = followedEdit, last.arrived, last.selected?.caseInsensitiveCompare(last.path) != .orderedSame,
              FilePath.isInside(last.path, folder) else { return }
        followedEdit = nil
    }

    private func folderSetChanged() {
        guard isRunning else { return }
        sync()
        monitor.show(model.shownFolders)
    }

    /// Files came or went, by znotes itself: not every folder is watched.
    func reload(_ folders: Set<String>) {
        guard isRunning else { return }
        for folder in folders where model.listing(of: folder) != nil { monitor.reload(folder) }
    }

    // MARK: Going to a file

    /// Expands the way to the path, selects it and scrolls to it. `expandsLast`: a folder to look into.
    /// `isOpenFile`: a file open in a tab, whether the tree knows that already or not.
    func reveal(_ path: String, expandsLast: Bool = false, isOpenFile: Bool = false) {
        guard isRunning else { return }
        rename?.leave()
        goesToOpenFile = isOpenFile
        openFileToFollow = nil
        followedEdit = nil
        advance(model.reveal(path, expandsLast: expandsLast))
    }

    /// The single selected row; nil with none or several.
    private var onlySelected: String? { outline.numberOfSelectedRows == 1 ? node(at: outline.selectedRow)?.key : nil }

    /// Goes to an edited file unless it is selected. Asked on every typed character: the disk is not touched and the rows
    /// are not walked when there is nothing to do. A name that is being typed in the tree is left alone.
    func follow(edited url: URL) {
        guard isRunning, rename == nil else { return }
        let path = url.path, selected = onlySelected
        if selected == path { return }
        // The row may have another spelling than the tab, or the file is not there to be selected.
        if let last = followedEdit, last.path == path, last.arrived ? last.selected == selected : model.isRevealing { return }
        reveal(url.standardizedFileURL.path, isOpenFile: true)
        followedEdit = (path, !model.isRevealing, onlySelected)
    }

    private func advance(_ step: TreeModel.RevealStep) {
        folderSetChanged()
        onChange?()
        switch step {
        case .read(let folder):
            // One that is read for the first time is on its way already.
            if model.listing(of: folder) != nil { monitor.reload(folder) }
        case .done(let path?):
            defer { arriveAfterEdit() }
            guard let row = row(of: path) else { return }
            outline.selectRowIndexes([row], byExtendingSelection: false)
            show(row)
            // Also when the row was selected before, which the outline does not report.
            selectionWasChosen()
            if goesToOpenFile, node(at: row)?.entry?.state == .closed { openFileToFollow = path }
            if model.isExpanded(path), model.listing(of: path) == nil { showWhenRead = path }
        case .done(nil): arriveAfterEdit()
        }
    }

    private func arriveAfterEdit() {
        if let path = followedEdit?.path { followedEdit = (path, true, onlySelected) }
    }

    /// Not at the edge: the neighbors are of interest too.
    private func show(_ row: Int) {
        view.layoutSubtreeIfNeeded()
        let clip = view.scrollView.contentView, r = outline.rect(ofRow: row)
        // Of an expanded folder some of the contents must be visible too.
        let isOpenFolder = node(at: row).map { !$0.children.isEmpty } ?? false
        let last = isOpenFolder ? min(row + 5, outline.numberOfRows - 1) : row
        let whole = r.union(outline.rect(ofRow: last))
        guard whole.minY < clip.bounds.minY || whole.maxY > clip.bounds.maxY else { return }
        scroll(to: r.midY - clip.bounds.height / 3)
    }

    private func scroll(to y: CGFloat) {
        let clip = view.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: min(max(0, y), max(0, outline.frame.height - clip.bounds.height))))
        view.scrollView.reflectScrolledClipView(clip)
    }

    // MARK: Renaming

    var selectedEntries: [Node] { entries(at: outline.selectedRowIndexes) }

    /// The file or folder has its new name on the disk, whoever renamed it in znotes. Its row stays selected and expanded.
    func renamed(_ old: String, to new: String, paths: [String: String]) {
        // Another window: the field is over a name inside the folder, or over the same one.
        if let rename, !rename.isBusy, rename.path == old || FilePath.isInside(rename.path, old) { rename.close() }
        func move(_ node: Node) {
            node.key = FilePath.moved(node.key, from: old, to: new)
            node.children.forEach(move)
        }
        move(root)
        model.rename(old, to: new, paths: paths)
        currentFolder = currentFolder.map { paths[$0] ?? FilePath.moved($0, from: old, to: new) }
        folderSetChanged()
        let parent = FilePath.parent(new)
        if isRunning, model.listing(of: parent) != nil { monitor.reload(parent) }
    }

    /// The field is gone. The row may have got another place in the order, also on another page.
    func renamingEnded(renamedTo new: String?) {
        rename = nil
        if let waiting = putOff {
            putOff = nil
            sync(waiting.all ? nil : waiting.folders)
        }
        if let new { reveal(new) }
    }

    // MARK: Model → outline

    func node(at row: Int) -> Node? { row >= 0 && row < outline.numberOfRows ? outline.item(atRow: row) as? Node : nil }

    private func row(of key: String) -> Int? { (0..<outline.numberOfRows).first { node(at: $0)?.key == key } }

    private func keys(at rows: IndexSet) -> Set<String> { Set(rows.compactMap { node(at: $0)?.key }) }

    /// Brings the rows of these folders (nil: all) up to date. What is selected and what is on the screen stays.
    private func sync(_ folders: Set<String>? = nil) {
        if rename != nil {
            putOff = ((putOff?.folders ?? []).union(folders ?? []), putOff?.all == true || folders == nil)
            return
        }
        isSyncing = true
        defer {
            isSyncing = false
            updateColumns()
        }
        let selected = keys(at: outline.selectedRowIndexes)
        let clip = view.scrollView.contentView, top = clip.bounds.minY
        let anchors = top > 0 ? anchors(from: top) : []
        guard sync(root, FilePath.root, folders) else { return }
        // The outline remembers numbers of rows.
        let rows = selected.isEmpty ? IndexSet() : IndexSet((0..<outline.numberOfRows).filter { selected.contains(node(at: $0)!.key) })
        if rows != outline.selectedRowIndexes { outline.selectRowIndexes(rows, byExtendingSelection: false) }
        if top > 0 { scroll(to: position(of: anchors) ?? top) }
    }

    /// A row on the screen, and how far the screen starts below its top.
    private struct Anchor {
        let key: String
        let offset: CGFloat
        let stat: FileStat?
    }

    /// The rows on the screen, from the top down.
    private func anchors(from top: CGFloat) -> [Anchor] {
        let first = outline.row(at: NSPoint(x: 1, y: top + 1))
        guard first >= 0 else { return [] }
        let bottom = top + view.scrollView.contentView.bounds.height
        return (first..<outline.numberOfRows).lazy.prefix { self.outline.rect(ofRow: $0).minY < bottom }.compactMap { row in
            self.node(at: row).map { Anchor(key: $0.key, offset: top - self.outline.rect(ofRow: row).minY, stat: $0.entry?.file.stat) }
        }
    }

    /// Where to scroll to so that the first row with the same date and size stays where it was. One with another may
    /// have gone to another place in the order, and the screen does not follow it. Nil: there is no such row.
    private func position(of anchors: [Anchor]) -> CGFloat? {
        for anchor in anchors {
            if let row = row(of: anchor.key), node(at: row)?.entry?.file.stat == anchor.stat {
                return outline.rect(ofRow: row).minY + anchor.offset
            }
        }
        return nil
    }

    /// True: rows came, went or moved.
    private func sync(_ node: Node, _ folder: String, _ folders: Set<String>?) -> Bool {
        var moved = false
        if folders?.contains(folder) != false || node.children.isEmpty {
            let rows = model.rows(in: folder)
            if rows.count == node.children.count, zip(rows, node.children).allSatisfy({ $0.key == $1.key }) {
                for (row, child) in zip(rows, node.children) {
                    let same = model.looksSame(child.row!, row)
                    child.row = row
                    if !same { outline.reloadItem(child) }
                }
            } else {
                node.children = children(rows, reusing: node.children)
                outline.reloadItem(node === root ? nil : node, reloadChildren: true)
                moved = true
            }
        }
        for child in node.children {
            guard let path = child.folder else { continue }
            if model.isExpanded(path) {
                // From the top down: the outline cannot expand a folder inside one that is collapsed yet.
                var rowsOf = folders
                if !outline.isItemExpanded(child) {
                    if child.children.isEmpty {
                        child.children = children(model.rows(in: path), reusing: [])
                        outline.reloadItem(child, reloadChildren: true)
                    }
                    outline.expandItem(child)
                    moved = true
                    // The rows it had before it was collapsed may be old.
                    rowsOf = nil
                }
                if sync(child, path, rowsOf) { moved = true }
            } else if outline.isItemExpanded(child) {
                outline.collapseItem(child)
                moved = true
            }
        }
        return moved
    }

    private func children(_ rows: [TreeModel.Row], reusing old: [Node]) -> [Node] {
        let known = Dictionary(old.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        return rows.map { row in
            guard let node = known[row.key] else { return Node(row) }
            node.row = row
            return node
        }
    }

    // MARK: Pages

    /// The selection goes: the user must not act on files that are not on the screen any more.
    func turn(_ folder: String, _ section: TreeModel.Section, to page: Int) {
        rename?.leave()
        model.cancelReveal()
        let pager = TreeModel.Row.pager(folder: folder, section, page: 0, pages: 0).key
        let keep = keys(at: outline.selectedRowIndexes) == [pager]
        model.setPage(page, of: section, in: folder)
        if !keep { outline.deselectAll(nil) }
        folderSetChanged()
        showPage(folder, section, pager)
    }

    /// The page starts at its beginning, wherever the user was in the one before. Its row of pages is at its end and stays
    /// out of sight when the page is longer than the screen. A page that is seen as a whole does not move the screen.
    private func showPage(_ folder: String, _ section: TreeModel.Section, _ pager: String) {
        let first = model.rows(in: folder).first {
            if case .entry(_, let file, _) = $0 { (file.kind == .folder) == (section == .folders) } else { false }
        }
        guard let start = first.flatMap({ row(of: $0.key) }), let end = row(of: pager) else { return }
        view.layoutSubtreeIfNeeded()
        let top = outline.rect(ofRow: start).minY, clip = view.scrollView.contentView.bounds
        if top < clip.minY || outline.rect(ofRow: end).maxY > clip.maxY { scroll(to: top) }
    }

    private func turnSelectedPager(_ by: Int) -> Bool {
        guard outline.selectedRowIndexes.count == 1, case .pager(let folder, let section, let page, _)? = node(at: outline.selectedRow)?.row
        else { return false }
        turn(folder, section, to: page + by)
        return true
    }

    // MARK: Commands

    /// Files and folders at the rows, from top to bottom.
    private func entries(at rows: IndexSet) -> [Node] { rows.compactMap { node(at: $0) }.filter { $0.entry != nil } }

    /// A right click on a row outside the selection is about that row alone.
    private var entriesForMenu: [Node] {
        let clicked = outline.clickedRow
        return entries(at: clicked >= 0 && !outline.selectedRowIndexes.contains(clicked) ? [clicked] : outline.selectedRowIndexes)
    }

    private func open(_ nodes: [Node]) {
        let files = nodes.compactMap { $0.folder == nil ? $0.entry?.path : nil }
        if !files.isEmpty { onOpen?(files) }
    }

    func activate(row: Int) {
        guard let node = node(at: row) else { return }
        if node.folder != nil {
            if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
        } else { open([node]) }
    }

    @objc private func doubleClicked(_ sender: Any?) { activate(row: outline.clickedRow) }

    /// A click on a row that is selected already, after the user was in another folder.
    @objc private func clicked(_ sender: Any?) {
        if outline.clickedRow >= 0 { selectionWasChosen() }
    }

    /// One folder: itself. One file: where it lies. Several rows: the folder all of them lie in, if there is one.
    private func selectionWasChosen() {
        let chosen = entries(at: outline.selectedRowIndexes)
        if chosen.count == 1, let folder = chosen[0].folder {
            currentFolder = folder
            return
        }
        let parents = Set(chosen.compactMap { $0.entry.map { FilePath.parent($0.path) } })
        if parents.count == 1 { currentFolder = parents.first }
    }

    @objc private func showCurrentClicked(_ sender: Any?) { onShowCurrent?() }

    @objc private func showViewOptions(_ sender: NSButton) {
        makeViewMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }

    func makeViewMenu() -> NSMenu {
        TreeViewOptions.menu(sort: model.sort, columns: columns, target: self,
                             sortAction: #selector(sortChosen(_:)), columnAction: #selector(columnChosen(_:)))
    }

    @objc private func sortChosen(_ item: NSMenuItem) {
        if let sort = (item.representedObject as? String).flatMap(TreeSort.init) { onSort?(sort) }
    }

    @objc private func columnChosen(_ item: NSMenuItem) {
        if let column = (item.representedObject as? String).flatMap(TreeColumn.init) { onToggleColumn?(column) }
    }

    private func selectAllEntries() {
        outline.selectRowIndexes(IndexSet((0..<outline.numberOfRows).filter { node(at: $0)?.entry != nil }), byExtendingSelection: false)
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        for (title, action) in [(L("Открыть", "Open"), #selector(openFromMenu(_:))),
                                (L("Переименовать", "Rename"), #selector(renameFromMenu(_:))),
                                (L("Вырезать", "Cut"), #selector(cutFromMenu(_:))), (L("Копировать", "Copy"), #selector(copyFromMenu(_:))),
                                (L("Вставить", "Paste"), #selector(pasteFromMenu(_:))), (L("Скопировать путь", "Copy Path"), #selector(copyPathFromMenu(_:)))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        for (title, action) in [(L("Добавить в избранное", "Add to Favorites"), #selector(addFavorite(_:))),
                                (L("Убрать из избранного", "Remove from Favorites"), #selector(removeFavorite(_:)))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Finder", action: nil, keyEquivalent: "").submenu = finder.menu
        return menu
    }

    @objc private func openFromMenu(_ sender: Any?) { open(entriesForMenu) }

    @objc private func renameFromMenu(_ sender: Any?) { startRenaming(entriesForMenu) }

    @objc private func copyPathFromMenu(_ sender: Any?) { copyPaths(entriesForMenu.compactMap { $0.entry?.path }) }

    // MARK: Cut, copy, paste

    /// Folders are not moved or copied.
    private func canDo(_ command: TreeOutlineView.FileCommand, _ nodes: [Node]) -> Bool {
        switch command {
        case .cut, .copy: !nodes.isEmpty && nodes.allSatisfy { $0.folder == nil }
        case .paste: folderToPaste(nodes) != nil && canPaste?() == true
        }
    }

    /// One folder: itself. Files: the folder they lie in.
    private func folderToPaste(_ nodes: [Node]) -> String? {
        if nodes.count == 1, let folder = nodes[0].folder { return folder }
        let parents = Set(nodes.compactMap { $0.folder == nil ? $0.entry.map { FilePath.parent($0.path) } : nil })
        return parents.count == 1 && nodes.allSatisfy { $0.folder == nil } ? parents.first : nil
    }

    private func perform(_ command: TreeOutlineView.FileCommand, _ nodes: [Node]) {
        guard canDo(command, nodes) else { return }
        switch command {
        case .cut, .copy: onCopyFiles?(nodes.compactMap { $0.entry?.path }, command == .cut)
        case .paste: if let folder = folderToPaste(nodes) { onPaste?(folder) }
        }
    }

    @objc private func cutFromMenu(_ sender: Any?) { perform(.cut, entriesForMenu) }
    @objc private func copyFromMenu(_ sender: Any?) { perform(.copy, entriesForMenu) }
    @objc private func pasteFromMenu(_ sender: Any?) { perform(.paste, entriesForMenu) }

    /// The folders the menu is about that are (true) or are not among the favorites.
    private func folders(favorite: Bool) -> [String] {
        entriesForMenu.compactMap(\.folder).filter { (isFavorite?($0) ?? false) == favorite }
    }

    @objc private func addFavorite(_ sender: Any?) { onFavorite?(folders(favorite: false), true) }
    @objc private func removeFavorite(_ sender: Any?) { onFavorite?(folders(favorite: true), false) }

    /// One path as it is; several as words for a shell, the same text a drop on the terminal gives.
    func copyPaths(_ paths: [String]) {
        guard let first = paths.first else { return }
        guard let text = paths.count == 1 ? first : ShellPath.escape(paths) else { onPathsRejected?(); return }
        MainWindowController.copyToPasteboard(text)
    }
}

extension FolderTree: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        // For folders only, and each of the two only where it has something to do.
        if item.action == #selector(addFavorite(_:)) || item.action == #selector(removeFavorite(_:)) {
            let any = !folders(favorite: item.action == #selector(removeFavorite(_:))).isEmpty
            item.isHidden = !any
            return any
        }
        // The choices of the view menu are about the tree, not about a row.
        if item.action == #selector(sortChosen(_:)) || item.action == #selector(columnChosen(_:)) { return true }
        let nodes = entriesForMenu
        if item.action == #selector(renameFromMenu(_:)) { return nodes.count == 1 }
        if item.action == #selector(pasteFromMenu(_:)) { return canDo(.paste, nodes) }
        if item.action == #selector(cutFromMenu(_:)) || item.action == #selector(copyFromMenu(_:)) {
            // Next to files folders only turn the commands off.
            item.isHidden = !nodes.isEmpty && nodes.allSatisfy { $0.folder != nil }
            return canDo(.copy, nodes)
        }
        return item.action == #selector(openFromMenu(_:)) ? nodes.contains { $0.folder == nil } : !nodes.isEmpty
    }
}

extension FolderTree: NSOutlineViewDataSource {
    private func children(of item: Any?) -> [Node] { (item as? Node ?? root).children }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(of: item).count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(of: item)[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Node)?.folder != nil }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let entry = (item as? Node)?.entry else { return nil }
        let p = NSPasteboardItem()
        p.setString(URL(fileURLWithPath: entry.path, isDirectory: entry.file.kind == .folder).absoluteString, forType: .fileURL)
        p.setString(entry.path, forType: .znTreePath)
        return p
    }

    // MARK: Dropping files on a folder

    /// The outline opens a collapsed folder the drag stays over.
    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        guard let target = dropTarget(info) else { return [] }
        // Always the folder under the pointer, never a place between rows.
        outline.setDropItem(target.node, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return .move
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let target = dropTarget(info) else { return false }
        onDrop?(target.files, target.folder)
        return true
    }

    private func dropTarget(_ info: NSDraggingInfo) -> (node: Node, folder: String, files: [String])? {
        // Only from a tree of this znotes, also of another window: Finder and another znotes have no source here.
        guard info.draggingSource is TreeOutlineView, info.draggingSourceOperationMask.contains(.move), canDrop?() == true,
              let node = node(at: outline.row(at: outline.convert(info.draggingLocation, from: nil))), let folder = node.folder,
              let files = draggedFiles(info) else { return nil }
        return (node, folder, files)
    }

    /// Asked for on every move of the pointer, so the disk is looked at once.
    private func draggedFiles(_ info: NSDraggingInfo) -> [String]? {
        if let dragged, dragged.number == info.draggingSequenceNumber { return dragged.files }
        let paths = info.draggingPasteboard.pasteboardItems?.compactMap { $0.string(forType: .znTreePath) } ?? []
        // Folders are not moved, and a link to a folder is one.
        let hasFolder = paths.contains { RenamedEntry($0, to: $0)?.isFolder == true }
        dragged = (info.draggingSequenceNumber, paths.isEmpty || hasFolder ? nil : paths)
        return dragged?.files
    }
}

extension FolderTree: NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let row = (item as? Node)?.row else { return nil }
        switch row {
        case .entry(let path, let entry, let state):
            let v = outline.makeView(withIdentifier: TreeEntryView.id, owner: nil) as? TreeEntryView ?? TreeEntryView()
            v.dates = dates
            v.columns = shownColumns
            v.show(entry, path: path, state: state, isCut: cut.contains(path))
            return v
        case .pager(let folder, let section, let page, let pages):
            let v = outline.makeView(withIdentifier: TreePagerView.id, owner: nil) as? TreePagerView ?? TreePagerView()
            v.show(section, page: page, pages: pages)
            v.onTurn = { [weak self] in self?.turn(folder, section, to: page + $0) }
            return v
        case .message(_, let message):
            let v = outline.makeView(withIdentifier: TreeMessageView.id, owner: nil) as? TreeMessageView ?? TreeMessageView()
            v.show(message)
            return v
        }
    }

    func outlineView(_ outlineView: NSOutlineView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        // The row of pages can be selected for the keyboard, but not together with files.
        let entries = proposed.filteredIndexSet { node(at: $0)?.entry != nil }
        if proposed.count == 1, let i = proposed.first, case .pager? = node(at: i)?.row { return proposed }
        return entries
    }

    func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
        (item as? Node)?.entry?.file.name
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard !isSyncing, let node = notification.userInfo?["NSObject"] as? Node, let path = node.folder else { return }
        // The outline also expands by itself the folders that were expanded inside a collapsed one: those are in the model.
        if !model.isExpanded(path) { currentFolder = path }
        // What is known about the folder is shown at once.
        model.expand(path)
        // Rows it had before it was collapsed are brought up to date after the outline has expanded it.
        if node.children.isEmpty { node.children = children(model.rows(in: path), reusing: []) }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isSyncing else { return }
        folderSetChanged()
        onChange?()
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        if !isSyncing { selectionWasChosen() }
    }

    func outlineViewItemWillCollapse(_ notification: Notification) {
        if !isSyncing, folderBeforeCollapse == nil { folderBeforeCollapse = currentFolder }
    }

    /// The rows of a collapsed folder stay in its node: the outline remembers which folders among them are expanded and
    /// does not keep the objects, so a new one at the address of a released one would be taken for an expanded folder.
    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !isSyncing, let node = notification.userInfo?["NSObject"] as? Node, let path = node.folder else { return }
        // The outline first reports the expanded folders inside the one being collapsed. They stay expanded in the model
        // and come back with it, unless ⌥ asks to collapse them all.
        if let above = outline.parent(forItem: node), !outline.isItemExpanded(above), NSApp.currentEvent?.modifierFlags.contains(.option) != true { return }
        if let before = folderBeforeCollapse ?? currentFolder {
            currentFolder = before == path || before.hasPrefix(path + "/") ? FilePath.parent(path) : before
        }
        folderBeforeCollapse = nil
        model.collapse(path)
        model.forgetHiddenListings()
        folderSetChanged()
        onChange?()
    }
}
