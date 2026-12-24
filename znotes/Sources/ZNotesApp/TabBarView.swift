import AppKit
import ZNotesCore

protocol TabBarDelegate: AnyObject {
    func tabBar(_ bar: TabBarView, didSelect index: Int)
    func tabBar(_ bar: TabBarView, didClose index: Int)
    func tabBar(_ bar: TabBarView, moveFrom from: Int, to: Int)
    func tabBarDidDoubleClickEmptyArea(_ bar: TabBarView)
    func tabBar(_ bar: TabBarView, menuFor index: Int) -> NSMenu?
    func tabBar(_ bar: TabBarView, didDropFiles urls: [URL])
}

struct TabItem {
    var title: String
    var tooltip: String?
    var isDirty: Bool
}

/// Document tab strip: click to select, drag to reorder, × or middle click to close, context menu.
final class TabBarView: NSView {
    weak var delegate: TabBarDelegate?
    private(set) var items: [TabItem] = []
    private(set) var selectedIndex = 0
    private var tabViews: [TabItemView] = []
    /// The active tab continues the editor below it: same background.
    var activeTabColor = NSColor.textBackgroundColor { didSet { tabViews.forEach { $0.needsDisplay = true } } }

    static let height: CGFloat = 30

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func update(items: [TabItem], selected: Int) {
        self.items = items
        selectedIndex = selected
        while tabViews.count < items.count {
            let v = TabItemView()
            v.bar = self
            addSubview(v)
            tabViews.append(v)
        }
        while tabViews.count > items.count { tabViews.removeLast().removeFromSuperview() }
        for (i, item) in items.enumerated() {
            let v = tabViews[i]
            v.index = i
            v.configure(item, selected: i == selected)
        }
        needsLayout = true
        needsDisplay = true
    }

    private func tabWidth() -> CGFloat {
        guard !items.isEmpty else { return 0 }
        let ideal: CGFloat = 180
        return max(70, min(ideal, (bounds.width - 8) / CGFloat(items.count)))
    }

    override func layout() {
        super.layout()
        let w = tabWidth()
        for (i, v) in tabViews.enumerated() where !v.isDragging {
            v.frame = NSRect(x: 4 + CGFloat(i) * w, y: 3, width: w - 2, height: bounds.height - 3)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.blended(withFraction: 0.04, of: .black)?.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { delegate?.tabBarDidDoubleClickEmptyArea(self) }
    }

    // Reordering: called by TabItemView while dragging.
    fileprivate func dragTab(_ view: TabItemView, toX x: CGFloat) {
        let w = tabWidth()
        guard w > 0 else { return }
        view.frame.origin.x = max(0, min(x, bounds.width - view.frame.width))
        let target = max(0, min(items.count - 1, Int((view.frame.midX - 4) / w)))
        if target != view.index {
            let from = view.index
            let moved = tabViews.remove(at: from)
            tabViews.insert(moved, at: target)
            for (i, v) in tabViews.enumerated() { v.index = i }
            delegate?.tabBar(self, moveFrom: from, to: target)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                for (i, v) in tabViews.enumerated() where !v.isDragging {
                    v.animator().frame.origin.x = 4 + CGFloat(i) * w
                }
            }
        }
    }

    fileprivate func endDrag() { needsLayout = true }

    fileprivate func select(_ index: Int) { delegate?.tabBar(self, didSelect: index) }
    fileprivate func close(_ index: Int) { delegate?.tabBar(self, didClose: index) }
    fileprivate func contextMenu(_ index: Int) -> NSMenu? { delegate?.tabBar(self, menuFor: index) }

    // File drops onto the tab strip open files.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        delegate?.tabBar(self, didDropFiles: urls)
        return true
    }
}

private final class TabItemView: NSView {
    weak var bar: TabBarView?
    var index = 0
    var isDragging = false
    private var selected = false
    private var dirty = false
    private var hovering = false
    private let label = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.lineBreakMode = .byTruncatingMiddle
        label.font = .systemFont(ofSize: 12)
        addSubview(label)
        closeButton.isBordered = false
        closeButton.bezelStyle = .regularSquare
        closeButton.title = ""
        closeButton.imagePosition = .imageOnly
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        addSubview(closeButton)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func configure(_ item: TabItem, selected: Bool) {
        label.stringValue = item.title
        toolTip = item.tooltip ?? item.title
        self.selected = selected
        dirty = item.isDirty
        label.textColor = selected ? .labelColor : .secondaryLabelColor
        updateCloseButton()
        needsDisplay = true
    }

    private func updateCloseButton() {
        // Dirty tabs show a dot that turns into × on hover.
        let symbol = (dirty && !hovering) ? "circle.fill" : "xmark"
        let config = NSImage.SymbolConfiguration(pointSize: dirty && !hovering ? 7 : 9, weight: .semibold)
        closeButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: L("Закрыть", "Close"))?
            .withSymbolConfiguration(config)
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.isHidden = !(dirty || hovering || selected)
        // ⌘W closes the active tab only. Assigned only when it changes: this also runs when the pointer enters the tab.
        let close = selected ? L("Закрыть вкладку (⌘W)", "Close tab (⌘W)") : L("Закрыть вкладку", "Close tab")
        if closeButton.toolTip != close { closeButton.toolTip = close }
        closeButton.setAccessibilityLabel(dirty ? L("Не сохранено. Закрыть", "Unsaved. Close") : L("Закрыть", "Close"))
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        label.frame = NSRect(x: 10, y: (h - 16) / 2, width: max(0, bounds.width - 34), height: 16)
        closeButton.frame = NSRect(x: bounds.width - 22, y: (h - 16) / 2, width: 16, height: 16)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; updateCloseButton(); needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; updateCloseButton(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 0).offsetBy(dx: 0, dy: 2), xRadius: 6, yRadius: 6)
        if selected {
            (bar?.activeTabColor ?? .textBackgroundColor).setFill()
            path.fill()
            NSColor.separatorColor.setStroke()
            path.lineWidth = 0.5
            path.stroke()
        } else if hovering {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            path.fill()
        }
    }

    @objc private func closeClicked() { bar?.close(index) }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { bar?.close(index) }
    }

    override func menu(for event: NSEvent) -> NSMenu? { bar?.contextMenu(index) }

    override func mouseDown(with event: NSEvent) {
        bar?.select(index)
        guard let window, let bar else { return }
        let start = event.locationInWindow
        let originX = frame.origin.x
        var dragged = false
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            let dx = next.locationInWindow.x - start.x
            if !dragged && abs(dx) < 4 { continue }
            if !dragged {
                dragged = true
                isDragging = true
                bar.addSubview(self) // bring to front
            }
            bar.dragTab(self, toX: originX + dx)
        }
        if dragged {
            isDragging = false
            bar.endDrag()
        }
    }
}
