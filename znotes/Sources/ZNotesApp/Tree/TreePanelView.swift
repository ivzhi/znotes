import AppKit
import ZNotesCore

/// The whole panel: a title with a button, the tree under it.
final class TreePanelView: NSView {
    static let headerHeight: CGFloat = 26
    let title = NSTextField(labelWithString: L("Файлы", "Files", note: "title of the panel with the folder tree"))
    let showCurrent = NSButton()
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
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        [title, showCurrent, scrollView].forEach(addSubview)
        autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: Self.headerHeight - 1, width: bounds.width, height: 1).fill()
    }

    override func layout() {
        super.layout()
        let h = Self.headerHeight - 1, text = title.intrinsicContentSize.height
        showCurrent.frame = NSRect(x: bounds.width - 30, y: 0, width: 24, height: h)
        title.frame = NSRect(x: 10, y: ((h - text) / 2).rounded(), width: max(0, bounds.width - 44), height: text)
        scrollView.frame = NSRect(x: 0, y: Self.headerHeight, width: bounds.width, height: max(0, bounds.height - Self.headerHeight))
        (scrollView.documentView as? NSOutlineView)?.sizeLastColumnToFit()
        needsDisplay = true
    }
}

/// Keys and commands that belong to the tree while it has the focus: nothing of them may reach the text.
final class TreeOutlineView: NSOutlineView {
    var onLeave: (() -> Void)?
    var onOpenSelection: (() -> Void)?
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
        case 36, 76: break // ↩ is for renaming, as in Finder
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

    // Files are not copied yet. The commands are here so that ⌘C, ⌘X and ⌘V in the tree do not reach the text.
    @objc func copy(_ sender: Any?) {}
    @objc func cut(_ sender: Any?) {}
    @objc func paste(_ sender: Any?) {}

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)), #selector(cut(_:)), #selector(paste(_:)): false
        case #selector(selectAll(_:)): numberOfRows > 0
        default: super.validateUserInterfaceItem(item)
        }
    }
}
