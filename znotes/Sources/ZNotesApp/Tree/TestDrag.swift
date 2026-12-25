import AppKit

/// For tests: the selected rows of the tree as they arrive at the place where they are dropped.
final class TestDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("znotes-drag-\(UUID().uuidString)"))
    let draggingSourceOperationMask: NSDragOperation = .copy
    let draggingSource: Any?

    init(_ tree: FolderTree) {
        draggingSource = tree.outline
        super.init()
        draggingPasteboard.clearContents()
        draggingPasteboard.writeObjects(tree.outline.selectedRowIndexes.compactMap { row in
            tree.outline.item(atRow: row).flatMap { tree.outlineView(tree.outline, pasteboardWriterForItem: $0) }
        })
    }

    deinit { draggingPasteboard.releaseGlobally() }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSequenceNumber: Int { 1 }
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
