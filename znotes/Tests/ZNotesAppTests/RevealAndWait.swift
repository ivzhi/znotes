import XCTest
@testable import ZNotesApp

extension XCTestCase {
    /// Reveals `folder` in the tree, expanded, and waits until it is there.
    func revealAndWait(_ folder: String, in tree: FolderTree, file: StaticString = #filePath, line: UInt = #line) {
        tree.reveal(folder, expandsLast: true)
        waitForTree(tree, "the next folder on the way to \(folder)", file: file, line: line) {
            tree.model.listing(of: folder) != nil && !tree.model.isRevealing
        }
    }

    /// Waits for what the tree is on its way to. The folders from `/` down are read one after another, and on a busy
    /// machine all of them take long. So this waits for each next folder to be read, not for all of them within one time:
    /// the limit is only for a folder that never comes.
    func waitForTree(_ tree: FolderTree, _ what: String, file: StaticString = #filePath, line: UInt = #line, until isShown: () -> Bool) {
        // Each folder once: one that other programs write into is read again and again, which is no step further.
        var read = Set<String>()
        let received = tree.monitor.onListing
        tree.monitor.onListing = { read.insert($0.path); received?($0) }
        defer { tree.monitor.onListing = received }
        var before = -1
        while !isShown(), read.count > before {
            before = read.count
            let end = Date().addingTimeInterval(60)
            while !isShown(), read.count == before, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        XCTAssertTrue(isShown(), what, file: file, line: line)
    }
}
