import AppKit
import QuickLookUI
import ZNotesCore

/// The whole panel: a title with a button, the tree under it.
final class TreePanelView: NSView {
    /// The line under the title continues the one under the tabs.
    static let headerHeight = TabBarView.height
    let title = NSTextField(labelWithString: L("Файлы", "Files", note: "title of the panel with the folder tree"))
    let showCurrent = NSButton()
    let viewOptions = NSButton()
    let favorites = FavoritesView()
    let header = TreeColumnsHeader()
    var onLayout: (() -> Void)?
    let scrollView = NSScrollView()

    init(outline: NSOutlineView) {
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 400))
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.textColor = .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        title.allowsExpansionToolTips = true
        let name = L("Показать текущий файл", "Show Current File", note: "button: finds the file of the active tab in the folder tree")
        showCurrent.image = NSImage(systemSymbolName: "scope", accessibilityDescription: name)
        showCurrent.imagePosition = .imageOnly
        showCurrent.isBordered = false
        showCurrent.refusesFirstResponder = true
        showCurrent.toolTip = name
        showCurrent.setAccessibilityLabel(name)
        let options = L("Вид дерева", "Tree View Options", note: "button over the folder tree: a menu with the sort order and the columns")
        viewOptions.image = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: options)
        viewOptions.imagePosition = .imageOnly
        viewOptions.isBordered = false
        viewOptions.refusesFirstResponder = true
        viewOptions.toolTip = options
        viewOptions.setAccessibilityLabel(options)
        header.isHidden = true
        favorites.isHidden = true
        favorites.onResize = { [weak self] in self?.needsLayout = true }
        header.onChange = { [weak self] in self?.needsLayout = true }
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        [title, viewOptions, showCurrent, favorites, header, scrollView].forEach(addSubview)
        autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: Self.headerHeight - 1, width: bounds.width, height: 1).fill()
        if !favorites.isHidden { NSRect(x: 0, y: favorites.frame.maxY, width: bounds.width, height: 1).fill() }
    }

    override func layout() {
        super.layout()
        place()
        let hadHeader = !header.isHidden
        onLayout?()
        // The width decides which columns there are, and they decide about their titles: a request for another layout
        // made from inside this one would be lost.
        if hadHeader == header.isHidden { place() }
    }

    private func place() {
        let h = Self.headerHeight - 1, text = title.intrinsicContentSize.height
        showCurrent.frame = NSRect(x: bounds.width - 30, y: 0, width: 24, height: h)
        viewOptions.frame = NSRect(x: bounds.width - 56, y: 0, width: 24, height: h)
        title.frame = NSRect(x: 10, y: ((h - text) / 2).rounded(), width: max(0, bounds.width - 70), height: text)
        var y = Self.headerHeight
        if !favorites.isHidden {
            // A long list scrolls and leaves most of the panel to the tree.
            let height = favorites.height(within: (max(0, bounds.height - y) * 0.4).rounded(.down))
            favorites.frame = NSRect(x: 0, y: y, width: bounds.width, height: height)
            y += height + 1
        }
        if !header.isHidden {
            header.frame = NSRect(x: 0, y: y, width: bounds.width, height: TreeColumnsHeader.height)
            y += TreeColumnsHeader.height
        }
        scrollView.frame = NSRect(x: 0, y: y, width: bounds.width, height: max(0, bounds.height - y))
        (scrollView.documentView as? NSOutlineView)?.sizeLastColumnToFit()
        needsDisplay = true
    }
}

/// Keys and commands that belong to the tree while it has the focus: nothing of them may reach the text.
final class TreeOutlineView: NSOutlineView {
    var onLeave: (() -> Void)?
    var onOpenSelection: (() -> Void)?
    var onRename: (() -> Void)?
    /// Turns the page when its row is selected; false: another row is.
    var onTurnSelected: ((Int) -> Bool)?
    var onSelectAll: (() -> Void)?
    /// Is there a menu for this row?
    var hasMenu: ((Int) -> Bool)?
    /// The user does something with the tree.
    var onUserEvent: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        onUserEvent?()
        let command = event.modifierFlags.contains(.command)
        switch event.keyCode {
        case 53: onLeave?()
        case 125 where command: onOpenSelection?()
        case 36, 76: if !command, !event.isARepeat { onRename?() } // as in Finder
        case 123 where !command && onTurnSelected?(-1) == true, 124 where !command && onTurnSelected?(1) == true: break
        default: super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        onUserEvent?()
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        onUserEvent?()
        super.scrollWheel(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0, hasMenu?(row) == true else { return nil }
        return super.menu(for: event)
    }

    override func selectAll(_ sender: Any?) { onSelectAll?() }

    // MARK: Quick Look

    let preview = TreePreview()

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { preview.begin(panel) }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { preview.end(panel) }

    enum FileCommand { case cut, copy, paste }
    var onFileCommand: ((FileCommand) -> Void)?
    var canDo: ((FileCommand) -> Bool)?

    // Also when there is nothing to do: ⌘C, ⌘X and ⌘V in the tree must not reach the text.
    @objc func copy(_ sender: Any?) { onFileCommand?(.copy) }
    @objc func cut(_ sender: Any?) { onFileCommand?(.cut) }
    @objc func paste(_ sender: Any?) { onFileCommand?(.paste) }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): canDo?(.copy) ?? false
        case #selector(cut(_:)): canDo?(.cut) ?? false
        case #selector(paste(_:)): canDo?(.paste) ?? false
        case #selector(selectAll(_:)): numberOfRows > 0
        default: super.validateUserInterfaceItem(item)
        }
    }
}
