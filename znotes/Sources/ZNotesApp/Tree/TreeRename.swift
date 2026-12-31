import AppKit
import ZNotesCore

/// The field over the name of a row. ↩ renames, Esc does not, leaving the field renames as in Finder. While it is
/// open, the rows of the tree stay as they are.
final class TreeRename: NSObject, NSTextFieldDelegate {
    let path: String
    let field: NSTextField = PieceField()
    let reason = TreeReasonView()
    private weak var tree: FolderTree?
    private weak var cell: TreeEntryView?
    private var name: String { FilePath.name(path) }
    /// The name is being changed on the disk.
    private(set) var isBusy = false
    /// The user is somewhere else already: the field cannot wait for another name.
    private var isLeft = false
    private var isClosed = false
    private var scrolling: NSObjectProtocol?

    init(_ path: String, isFolder: Bool, in cell: TreeEntryView, of tree: FolderTree) {
        self.path = path
        self.tree = tree
        self.cell = cell
        super.init()
        field.stringValue = name
        field.font = .systemFont(ofSize: 12)
        field.isBordered = true
        field.focusRingType = .none
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.cell?.usesSingleLineMode = true
        field.delegate = self
        field.setAccessibilityLabel(L("Новое имя", "New name", note: "field over the name of a file in the folder tree"))
        cell.editor = field
        cell.layoutSubtreeIfNeeded()
        reason.isHidden = true
        tree.view.addSubview(reason)
        let clip = tree.view.scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        scrolling = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
            self?.placeReason()
        }
        field.window?.makeFirstResponder(field)
        // The extension stays, as in Finder.
        let stem = isFolder ? name : (name as NSString).deletingPathExtension
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: (stem as NSString).length)
    }

    // MARK: Keys

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)): commit()
        case #selector(NSResponder.cancelOperation(_:)): if !isBusy { close() }
        default: return false
        }
        return true
    }

    func controlTextDidChange(_ notification: Notification) { show(nil) }

    func controlTextDidEndEditing(_ notification: Notification) {
        let selection = (notification.userInfo?["NSFieldEditor"] as? NSText)?.selectedRange
        // Later: only then it is known who has the focus.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isClosed else { return }
            guard let window = self.field.window else { return self.close() }
            // The table moves its rows to another view when a folder has finished expanding: the user has not left.
            // AppKit gives the focus back, but selects the whole name with the extension.
            if window.firstResponder === window { window.makeFirstResponder(self.field) }
            if let editor = self.field.currentEditor(), window.firstResponder === editor {
                if let selection { editor.selectedRange = selection }
                return
            }
            self.isLeft = true
            self.commit()
        }
    }

    private func commit() {
        guard !isBusy, !isClosed else { return }
        let new = field.stringValue
        guard new != name else { return close() }
        send(new)
    }

    private func send(_ new: String) {
        guard let tree, let onRename = tree.onRename else { return close() }
        isBusy = true
        onRename(path, new) { [weak self, weak tree, name] reason in
            // The field may be gone by now: the reason is shown all the same.
            guard let self, !self.isClosed else {
                if let reason { tree?.onRenameFailed?(name, reason) }
                return
            }
            self.isBusy = false
            // The selection is where the user went.
            guard let reason else { return self.close(renamedTo: self.isLeft ? nil : new) }
            guard self.isLeft else { return self.show(reason) }
            self.close()
            tree?.onRenameFailed?(name, reason)
        }
    }

    /// The tree is about to show something else: the field goes at once, the typed name is applied.
    func leave() {
        guard !isClosed else { return }
        let new = field.stringValue, isTyped = !isBusy && new != name
        close()
        if isTyped { send(new) }
    }

    /// For tests: the name as if it was typed, and ↩.
    func testCommit(_ name: String) {
        field.currentEditor()?.string = name
        field.stringValue = name
        commit()
    }

    /// The field goes. The rows get what has changed in the meantime.
    func close(renamedTo new: String? = nil) {
        guard !isClosed else { return }
        isClosed = true
        if let scrolling { NotificationCenter.default.removeObserver(scrolling) }
        let hadFocus = field.currentEditor() != nil && !isLeft
        reason.removeFromSuperview()
        if hadFocus, let tree { field.window?.makeFirstResponder(tree.outline) }
        cell?.editor = nil
        tree?.renamingEnded(renamedTo: new.map { FilePath.join(FilePath.parent(path), $0) })
    }

    // MARK: Reason

    private func show(_ text: String?) {
        guard text != nil || !reason.isHidden else { return }
        reason.label.stringValue = text ?? ""
        reason.isHidden = text == nil
        placeReason()
        guard let text else { return }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// Under the field, or above it at the bottom of the panel.
    func placeReason() {
        guard !reason.isHidden, let panel = tree?.view, let cell else { return }
        let row = cell.convert(cell.bounds, to: panel), area = panel.scrollView.frame
        let width = max(80, area.width - 12), height = reason.height(forWidth: width)
        let below = row.maxY + 2, y = below + height <= area.maxY ? below : row.minY - height - 2
        reason.frame = NSRect(x: area.minX + 6, y: min(max(area.minY + 2, y), max(area.minY + 2, area.maxY - height - 2)), width: width, height: height)
    }
}

/// Why the name was not changed.
final class TreeReasonView: NSView {
    let label = NSTextField(wrappingLabelWithString: "")
    private static let inset = NSSize(width: 7, height: 5)

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 11)
        label.isSelectable = false // a click must not take the focus from the field
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func height(forWidth width: CGFloat) -> CGFloat {
        let room = NSRect(x: 0, y: 0, width: width - 2 * Self.inset.width, height: 10_000)
        return (label.cell?.cellSize(forBounds: room).height ?? 0).rounded(.up) + 2 * Self.inset.height
    }

    override func layout() {
        super.layout()
        label.frame = bounds.insetBy(dx: Self.inset.width, dy: Self.inset.height)
    }

    override func mouseDown(with event: NSEvent) {} // not to the row under it

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        NSColor.windowBackgroundColor.setFill()
        shape.fill()
        NSColor.systemRed.withAlphaComponent(0.12).setFill()
        shape.fill()
        NSColor.systemRed.setStroke()
        shape.stroke()
    }
}

extension FolderTree {
    /// Exactly one file or folder can be renamed at a time.
    func startRenaming(_ nodes: [Node]? = nil) {
        let nodes = nodes ?? selectedEntries
        guard nodes.count == 1, let entry = nodes[0].entry, isRunning, rename?.path != entry.path else { return }
        rename?.leave()
        model.cancelReveal()
        let row = outline.row(forItem: nodes[0])
        guard row >= 0 else { return }
        outline.selectRowIndexes([row], byExtendingSelection: false)
        outline.scrollRowToVisible(row)
        guard let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? TreeEntryView else { return }
        rename = TreeRename(entry.path, isFolder: entry.file.kind == .folder, in: cell, of: self)
    }
}
