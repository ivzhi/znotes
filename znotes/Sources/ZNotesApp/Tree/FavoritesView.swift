import AppKit
import ZNotesCore

/// Tells whether the favorite folders are there. The disk is asked in the background: it may not answer.
final class FolderAvailability {
    var onChange: (() -> Void)?
    private var missing = Set<String>()
    /// Asked and not answered yet, since when.
    private var asked: [String: Date] = [:]
    /// Concurrent: one dead disk does not hold the others.
    private let queue = DispatchQueue(label: "znotes.favorites", qos: .utility, attributes: .concurrent)
    private let isFolder: @Sendable (String) -> Bool

    init(isFolder: @escaping @Sendable (String) -> Bool = FolderAvailability.isFolderOnDisk) { self.isFolder = isFolder }

    static let isFolderOnDisk: @Sendable (String) -> Bool = { path in
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    func isAvailable(_ path: String) -> Bool { !missing.contains(path) }

    func check(_ paths: [String]) {
        for path in paths {
            if let since = asked[path] {
                // A disk that is silent for so long is as good as gone. No second thread waits for it.
                if -since.timeIntervalSinceNow > 1, missing.insert(path).inserted { onChange?() }
                continue
            }
            asked[path] = Date()
            queue.async { [isFolder, weak self] in
                let there = isFolder(path)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.asked[path] = nil
                    let changed = there ? self.missing.remove(path) != nil : self.missing.insert(path).inserted
                    if changed { self.onChange?() }
                }
            }
        }
    }
}

/// The favorite folders over the tree. A click goes to the folder; the keyboard stays in the tree.
final class FavoritesView: NSScrollView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    struct Item: Equatable {
        let path: String
        let title: String
        /// The folder above, when another favorite has the same name.
        let detail: String
        var isAvailable = true
    }

    static let rowHeight: CGFloat = 21
    private(set) var items: [Item] = []
    let table = NSTableView()
    var onOpen: ((String) -> Void)?
    var onRemove: ((String) -> Void)?
    var onCopyPath: ((String) -> Void)?
    /// Another number of rows.
    var onResize: (() -> Void)?

    init() {
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("favorite"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .fullWidth
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = NSSize(width: 4, height: 0)
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.refusesFirstResponder = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked(_:))
        table.setAccessibilityLabel(L("Избранные папки", "Favorite Folders"))
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        documentView = table
        hasVerticalScroller = true
        autohidesScrollers = true
        borderType = .noBorder
        drawsBackground = false
    }

    required init?(coder: NSCoder) { fatalError() }

    static func items(_ paths: [String]) -> [Item] {
        let names = paths.map { $0 == FilePath.root ? $0 : FilePath.name($0) }
        let count = Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +)
        return zip(paths, names).map { path, name in
            let above = FilePath.parent(path)
            return Item(path: path, title: name, detail: count[name]! > 1 ? (above == FilePath.root ? above : FilePath.name(above)) : "")
        }
    }

    /// No room is taken by an empty list.
    func show(_ paths: [String]) {
        guard paths != items.map(\.path) else { return }
        items = Self.items(paths)
        isHidden = items.isEmpty
        table.reloadData()
        superview?.needsDisplay = true
        onResize?()
    }

    func setAvailable(_ isAvailable: (String) -> Bool) {
        for i in items.indices where items[i].isAvailable != isAvailable(items[i].path) {
            items[i].isAvailable.toggle()
            table.reloadData(forRowIndexes: [i], columnIndexes: [0])
        }
    }

    /// Whole rows, at least one.
    func height(within most: CGFloat) -> CGFloat {
        CGFloat(min(items.count, max(1, Int(most / Self.rowHeight)))) * Self.rowHeight
    }

    override func layout() {
        super.layout()
        table.sizeLastColumnToFit()
    }

    func open(row: Int) {
        if items.indices.contains(row), items[row].isAvailable { onOpen?(items[row].path) }
    }

    @objc private func clicked(_ sender: Any?) { open(row: table.clickedRow) }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let view = tableView.makeView(withIdentifier: FavoriteView.id, owner: nil) as? FavoriteView ?? FavoriteView()
        view.show(items[row])
        view.onPress = { [weak self, weak view] in
            guard let self, let view else { return }
            self.open(row: self.table.row(for: view))
        }
        return view
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        fill(menu, row: table.clickedRow)
    }

    func fill(_ menu: NSMenu, row: Int) {
        guard items.indices.contains(row) else { return }
        for (title, action) in [(L("Убрать из избранного", "Remove from Favorites"), #selector(removeFromMenu(_:))),
                                (L("Скопировать путь", "Copy Path"), #selector(copyFromMenu(_:)))] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = items[row].path
        }
    }

    @objc private func removeFromMenu(_ item: NSMenuItem) { (item.representedObject as? String).map { onRemove?($0) } }
    @objc private func copyFromMenu(_ item: NSMenuItem) { (item.representedObject as? String).map { onCopyPath?($0) } }
}

/// A star, the name, and the folder above when the name alone does not tell.
final class FavoriteView: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("favorite")
    private let icon = NSImageView()
    let label = NSTextField(labelWithString: "")
    var onPress: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.id
        icon.image = NSImage(systemSymbolName: "star", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        [icon, label].forEach(addSubview)
        textField = label
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }

    func show(_ item: FavoritesView.Item) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        let text = NSMutableAttributedString(string: item.title, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor])
        if !item.detail.isEmpty {
            text.append(NSAttributedString(string: " — " + item.detail,
                                           attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        label.attributedStringValue = text
        alphaValue = item.isAvailable ? 1 : 0.4
        var words = [item.title, item.detail].filter { !$0.isEmpty }
        var tip = item.path
        if !item.isAvailable {
            let gone = L("недоступна", "unavailable", note: "a favorite folder that is not there now, e.g. its disk is not connected")
            words.append(gone)
            tip += "\n" + gone
        }
        toolTip = tip
        setAccessibilityLabel(words.joined(separator: ", "))
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height, height = label.intrinsicContentSize.height
        icon.frame = NSRect(x: 8, y: (h - 16) / 2, width: 16, height: 16)
        label.frame = NSRect(x: 28, y: ((h - height) / 2).rounded(), width: max(0, bounds.width - 33), height: height)
    }
}
