import XCTest
@testable import ZNotesCore

/// Order, pages, hidden files and the way to a file, without a disk.
final class TreeModelTests: XCTestCase {
    private func file(_ name: String, hidden: Bool = false) -> FileEntry { FileEntry(name: name, kind: .file, isHidden: hidden) }
    private func folder(_ name: String, hidden: Bool = false) -> FileEntry { FileEntry(name: name, kind: .folder, isHidden: hidden) }
    private func names(_ model: TreeModel, _ folder: String = "/") -> [String] {
        model.rows(in: folder).map {
            switch $0 {
            case .entry(let path, _, let state): FilePath.name(path) + (state == .closed ? "" : state == .open ? "*" : "!")
            case .pager(_, let section, let page, let pages): "\(section) \(page + 1)/\(pages)"
            case .message(_, let m): "\(m)"
            }
        }
    }

    func testFoldersFirstAndNamesAsInFinder() {
        let model = TreeModel()
        XCTAssertEqual(names(model), [])
        XCTAssertTrue(model.setListing(DirectoryListing(path: "/", entries: [file("file10"), file("File2"), folder("z"), file("file1"), folder("B"), folder("a")])))
        XCTAssertEqual(names(model), ["a", "B", "z", "file1", "File2", "file10"])
    }

    /// AC-13, AC-14.
    func testOpenFilesAreFirst() {
        let model = TreeModel()
        model.setListing(DirectoryListing(path: "/", entries: ["a", "b", "c", "d"].map { file($0) }))
        XCTAssertEqual(model.setOpen(["/d": false, "/c": false, "/else/x": false]), ["/"])
        XCTAssertEqual(names(model), ["c*", "d*", "a", "b"])
        XCTAssertEqual(model.setOpen(["/d": false, "/c": true, "/else/x": false]), ["/"])
        XCTAssertEqual(names(model), ["c!", "d*", "a", "b"])
        XCTAssertEqual(model.setOpen(["/d": false, "/c": true]), [], "another folder")
        XCTAssertEqual(model.setOpen([:]), ["/"])
        XCTAssertEqual(names(model), ["a", "b", "c", "d"])
    }

    /// The folder was reached through a link, and the file has a link of its own: both rows are the open file.
    func testOpenFilesAreFoundThroughLinks() {
        let model = TreeModel(expanded: ["/tmp"])
        model.setListing(DirectoryListing(path: "/", entries: [FileEntry(name: "tmp", kind: .folder, linkTarget: "private/tmp", linkedPath: "/private/tmp", isHidden: true)]))
        model.setListing(DirectoryListing(path: "/tmp", realPath: "/private/tmp", entries: [file("a"), file("b"),
            FileEntry(name: "link", kind: .file, linkTarget: "b", linkedPath: "/private/tmp/b")]))
        XCTAssertEqual(model.setOpen(["/private/tmp/b": true]), ["/tmp"])
        XCTAssertEqual(names(model, "/tmp"), ["b!", "link!", "a"])
    }

    /// AC-18.
    func testPages() throws {
        let model = TreeModel()
        model.setListing(DirectoryListing(path: "/", entries: (1...250).map { file("f\($0)") } + (1...150).map { folder("d\($0)") }))
        _ = model.setOpen(["/f250": false])
        var rows = names(model)
        XCTAssertEqual(rows.count, 100 + 1 + 100 + 1)
        XCTAssertEqual(rows[100], "folders 1/2")
        XCTAssertEqual(rows[101], "f250*", "the open file is on the first page")
        XCTAssertEqual(rows.last, "files 1/3")
        model.setPage(1, of: .folders, in: "/")
        model.setPage(99, of: .files, in: "/")
        rows = names(model)
        XCTAssertEqual(rows.count, 50 + 1 + 50 + 1, "turned separately, not further than the last one")
        XCTAssertEqual(rows.last, "files 3/3")
        XCTAssertEqual(rows[rows.count - 2], "f249", "the whole folder is sorted, not the page")
        // Files went away: the page does not exist any more.
        model.setListing(DirectoryListing(path: "/", entries: (1...120).map { file("f\($0)") }))
        XCTAssertEqual(names(model).last, "files 2/2")
        model.setListing(DirectoryListing(path: "/", entries: (1...100).map { file("f\($0)") }))
        XCTAssertEqual(names(model).count, 100, "one page needs no pager")
    }

    /// AC-19 for the model itself.
    func testPageSizeStaysInItsLimits() {
        XCTAssertEqual(TreeModel(pageSize: 500).pageSize, 100)
        let model = TreeModel(pageSize: 1)
        XCTAssertEqual(model.pageSize, 10)
        model.pageSize = 1000
        XCTAssertEqual(model.pageSize, 100)
    }

    func testHiddenFiles() {
        let model = TreeModel()
        model.setListing(DirectoryListing(path: "/", entries: [file(".a", hidden: true), file(".b", hidden: true), file("c"), folder(".d", hidden: true)]))
        XCTAssertEqual(names(model), ["c"])
        _ = model.setOpen(["/.b": false])
        XCTAssertEqual(names(model), [".b*", "c"], "an open file is shown")
        model.showsHidden = true
        XCTAssertEqual(names(model), [".d", ".b*", ".a", "c"])
    }

    func testWayToAFile() {
        let model = TreeModel(pageSize: 10)
        XCTAssertEqual(model.reveal("/tmp/deep/f25"), .read("/"))
        model.setListing(DirectoryListing(path: "/", entries: [folder("tmp", hidden: true), folder("usr", hidden: true), file("x")]))
        XCTAssertEqual(model.continueReveal(), .read("/tmp"))
        XCTAssertEqual(model.shownFolders, ["/", "/tmp"])
        XCTAssertEqual(names(model), ["tmp", "x"], "only the hidden folder on the way")
        model.setListing(DirectoryListing(path: "/tmp", entries: [folder("deep")] + (0..<30).map { folder("a\($0)") }))
        XCTAssertEqual(model.continueReveal(), .read("/tmp/deep"))
        XCTAssertEqual(names(model, "/tmp").last, "folders 4/4", "the page of the folder")
        model.setListing(DirectoryListing(path: "/tmp/deep", entries: (1...30).map { file("f\($0)") }))
        XCTAssertEqual(model.continueReveal(), .done("/tmp/deep/f25"))
        XCTAssertTrue(names(model, "/tmp/deep").contains("f25"))
        XCTAssertFalse(model.isRevealing)
        // Everything is known now: no reading.
        XCTAssertEqual(model.reveal("/TMP/deep/F3"), .done("/tmp/deep/f3"))
        XCTAssertEqual(names(model, "/tmp/deep").last, "files 1/3")
        XCTAssertEqual(model.reveal("/tmp/deep", expandsLast: true), .done("/tmp/deep"))
    }

    func testWayToAFileThatIsNotThere() {
        let model = TreeModel()
        model.setListing(DirectoryListing(path: "/", entries: [folder("a")]))
        model.setListing(DirectoryListing(path: "/a", entries: []))
        XCTAssertEqual(model.reveal("/a/new"), .read("/a"), "the listing may be older than the file")
        model.setListing(DirectoryListing(path: "/a", entries: [file("new")]))
        XCTAssertEqual(model.continueReveal(), .done("/a/new"))
        XCTAssertEqual(model.reveal("/a/gone"), .read("/a"))
        model.setListing(DirectoryListing(path: "/a", entries: [file("new")]))
        XCTAssertEqual(model.continueReveal(), .done("/a"), "as far as there is a way")
        XCTAssertEqual(model.reveal("/a/gone"), .read("/a"))
        model.cancelReveal()
        XCTAssertEqual(model.continueReveal(), .done(nil))
    }

    /// Only what the user expanded and sees may be read (NFR-3).
    func testShownFolders() {
        let model = TreeModel(expanded: ["/a/b", "/a", "/c", "relative", "/a"], pageSize: 10)
        XCTAssertEqual(model.shownFolders, ["/"], "nothing is known about the others yet")
        model.setListing(DirectoryListing(path: "/", entries: [folder("a"), folder("c"), folder("d")]))
        XCTAssertEqual(model.shownFolders, ["/", "/a", "/c"])
        model.setListing(DirectoryListing(path: "/a", entries: [folder("b")]))
        XCTAssertEqual(model.shownFolders, ["/", "/a/b", "/a", "/c"], "in the order of expanding")
        model.collapse("/a")
        XCTAssertEqual(model.shownFolders, ["/", "/c"])
        XCTAssertTrue(model.isExpanded("/a/b"), "comes back with its folder")
        model.expand("/a")
        XCTAssertEqual(model.shownFolders, ["/", "/a/b", "/c", "/a"])
        // Another page: its contents are not in the tree.
        model.setListing(DirectoryListing(path: "/", entries: (0..<10).map { folder("0\($0)") } + [folder("a"), folder("c")]))
        XCTAssertEqual(model.shownFolders, ["/"])
    }

    /// After a restart the expanded folders are there, whatever page they are on.
    func testFirstPageIsTheOneOfTheExpandedFolder() {
        let model = TreeModel(expanded: ["/d10", "/d25"], pageSize: 10)
        model.setListing(DirectoryListing(path: "/", entries: (10..<40).map { folder("d\($0)") }))
        XCTAssertEqual(names(model).last, "folders 2/3")
        XCTAssertEqual(model.shownFolders, ["/", "/d25"])
        model.setPage(0, of: .folders, in: "/")
        model.setListing(DirectoryListing(path: "/", entries: (10..<41).map { folder("d\($0)") }))
        XCTAssertEqual(names(model).last, "folders 1/4", "only the first time")
        model.pageSize = 15
        XCTAssertEqual(names(model).last, "folders 2/3")
    }

    func testMessages() {
        let model = TreeModel()
        XCTAssertTrue(model.setSlow("/"))
        XCTAssertFalse(model.setSlow("/"))
        XCTAssertEqual(names(model), ["loading"])
        XCTAssertTrue(model.setListing(DirectoryListing(path: "/")), "an empty folder: the message goes away")
        XCTAssertEqual(names(model), [])
        XCTAssertFalse(model.setSlow("/"), "its old contents are on the screen")
        model.setListing(DirectoryListing(path: "/", failure: .noAccess))
        XCTAssertEqual(names(model), ["failure(ZNotesCore.DirectoryListing.Failure.noAccess)"])
    }

    func testOtherDatesAreNotAnotherLook() {
        let model = TreeModel()
        model.setListing(DirectoryListing(path: "/", entries: [FileEntry(name: "a", kind: .file, modified: 1, size: 1)]))
        XCTAssertFalse(model.setListing(DirectoryListing(path: "/", entries: [FileEntry(name: "a", kind: .file, modified: 2, size: 2)])))
        guard case .entry(_, let e, _)? = model.rows(in: "/").first else { return XCTFail() }
        XCTAssertEqual(e.size, 2)
    }

    /// 10 000 files on the main thread (NFR-2); the limit has a large margin for a busy machine.
    func testBigFolderIsArrangedQuickly() {
        let model = TreeModel()
        let listing = DirectoryListing(path: "/", entries: (0..<10_000).map { file("file \($0).txt") })
        let start = Date()
        model.setListing(listing)
        XCTAssertEqual(model.rows(in: "/").count, 101)
        _ = model.setOpen(["/file 9999.txt": true])
        XCTAssertEqual(names(model).first, "file 9999.txt!")
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.1)
    }
}
