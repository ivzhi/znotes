import AppKit

/// For tests: the selected rows of the tree as they arrive at the place where they are dropped.
final class TestDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("znotes-drag-\(UUID().uuidString)"))
    /// What the tree allows, or what is left of it with a key held down.
    var draggingSourceOperationMask: NSDragOperation = [.copy, .move]
    var draggingSource: Any?
    let draggingSequenceNumber: Int
    private(set) var draggingLocation = NSPoint.zero
    private static var count = 0

    init(_ tree: FolderTree) {
        draggingSource = tree.outline
        Self.count += 1
        draggingSequenceNumber = Self.count
        super.init()
        draggingPasteboard.clearContents()
        draggingPasteboard.writeObjects(tree.outline.selectedRowIndexes.compactMap { row in
            tree.outline.item(atRow: row).flatMap { tree.outlineView(tree.outline, pasteboardWriterForItem: $0) }
        })
    }

    deinit { draggingPasteboard.releaseGlobally() }

    private(set) weak var draggingDestinationWindow: NSWindow?

    /// The pointer goes to the middle of a row of this tree, or of its empty space.
    func hover(_ tree: FolderTree, _ path: String?) {
        let rect = tree.testRow(path).map { tree.outline.rect(ofRow: $0) } ?? NSRect(x: 0, y: tree.outline.bounds.maxY + 40, width: 20, height: 1)
        draggingLocation = tree.outline.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        draggingDestinationWindow = tree.outline.window
    }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

extension FolderTree {
    func testRow(_ path: String?) -> Int? { (0..<outline.numberOfRows).first { node(at: $0)?.entry?.path == path } }
}
