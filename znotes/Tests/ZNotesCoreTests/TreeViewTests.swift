import XCTest
@testable import ZNotesCore

/// Sort orders, dates and sizes, and the favorite folders, without the window.
final class TreeViewTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-view-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func file(_ name: String, created: Double = 0, modified: Double = 0, size: Int64 = 0) -> FileEntry {
        FileEntry(name: name, kind: .file, created: created, modified: modified, size: size)
    }

    private func names(_ model: TreeModel) -> [String] {
        model.rows(in: "/").compactMap { if case .entry(let path, _, _) = $0 { FilePath.name(path) } else { nil } }
    }

    private var sample: DirectoryListing {
        DirectoryListing(path: "/", entries: [
            file("a", created: 1, modified: 30, size: 5), file("b", created: 3, modified: 10, size: 50),
            file("c", created: 2, modified: 20, size: 500), file("d", created: 2, modified: 20, size: 50),
            FileEntry(name: "y", kind: .folder, created: 9, modified: 9, size: 900), FileEntry(name: "x", kind: .folder, created: 1, modified: 1, size: 1),
        ])
    }

    /// AC-16: folders by name and above, the open files first, equal values by name.
    func testSortOrders() {
        let model = TreeModel()
        model.setListing(sample)
        _ = model.setOpen(["/a": false, "/c": false])
        let expected: [TreeSort: [String]] = [
            .name: ["a", "c", "b", "d"], .created: ["c", "a", "b", "d"], .modified: ["a", "c", "d", "b"], .size: ["c", "a", "b", "d"],
        ]
        for sort in TreeSort.allCases {
            model.sort = sort
            XCTAssertEqual(names(model), ["x", "y"] + expected[sort]!, "\(sort)")
        }
    }

    func testAnotherSortStartsAtTheFirstPageOfFiles() {
        let model = TreeModel(pageSize: 10)
        model.setListing(DirectoryListing(path: "/", entries: (10..<40).map { file("f\($0)", size: Int64($0)) }))
        model.setPage(2, of: .files, in: "/")
        model.sort = .size
        XCTAssertEqual(names(model).first, "f39")
    }

    func testNewSizesChangeTheOrder() {
        let model = TreeModel()
        model.setListing(sample)
        model.sort = .size
        XCTAssertTrue(model.update(["a": FileStat(created: 1, modified: 40, size: 5000)], in: "/"))
        XCTAssertEqual(names(model), ["x", "y", "a", "c", "b", "d"])
        XCTAssertFalse(model.update([:], in: "/"))
        XCTAssertFalse(model.update(["a": FileStat(created: 1, modified: 40, size: 1)], in: "/unknown"))
    }

    /// Another size matters only when it is shown or sorted by.
    func testListingWithOtherSizes() {
        let model = TreeModel()
        let grown = DirectoryListing(path: "/", entries: [file("a", size: 2)])
        model.setListing(DirectoryListing(path: "/", entries: [file("a", size: 1)]))
        XCTAssertFalse(model.setListing(grown))
        model.columns = [.size]
        XCTAssertTrue(model.setListing(DirectoryListing(path: "/", entries: [file("a", size: 3)])))
        let a = TreeModel.Row.entry(path: "/a", file("a", size: 1), .closed), b = TreeModel.Row.entry(path: "/a", file("a", size: 2), .closed)
        XCTAssertFalse(model.looksSame(a, b))
        model.columns = [.created]
        XCTAssertTrue(model.looksSame(a, b))
    }

    func testChangedStatsOfFilesAndLinks() throws {
        let path = directory.path
        try Data("1".utf8).write(to: directory.appendingPathComponent("a"))
        try Data("1".utf8).write(to: directory.appendingPathComponent("b"))
        try FileManager.default.createSymbolicLink(atPath: path + "/link", withDestinationPath: "a")
        let listing = DirectoryListing.read(path)
        XCTAssertEqual(DirectoryListing.changedStats(of: listing.files, in: path), [:])
        try Data("12345".utf8).write(to: directory.appendingPathComponent("a"))
        let changed = DirectoryListing.changedStats(of: listing.files, in: path)
        XCTAssertEqual(changed.keys.sorted(), ["a", "link"])
        XCTAssertEqual(changed["link"]?.size, 5)
        try FileManager.default.removeItem(atPath: path + "/b")
        XCTAssertNil(DirectoryListing.changedStats(of: listing.files, in: path)["b"], "a file that is gone keeps what was known")
        XCTAssertEqual(DirectoryListing.changedStats(of: listing.files, in: path + "/none"), [:])
    }

    // MARK: Favorites

    func testFavoritesAreKept() {
        let url = directory.appendingPathComponent("favorites.json")
        XCTAssertEqual(Favorites.load(from: url).paths, [])
        var favorites = Favorites()
        favorites.add("/a/b")
        favorites.add("/c")
        favorites.add("/a/b")
        favorites.save(to: url)
        XCTAssertEqual(Favorites.load(from: url).paths, ["/a/b", "/c"])
        favorites.remove("/a/b")
        favorites.save(to: url)
        XCTAssertEqual(Favorites.load(from: url).paths, ["/c"])
    }

    func testDamagedFavoritesAreSetAside() throws {
        let url = directory.appendingPathComponent("favorites.json")
        try Data("{broken".utf8).write(to: url)
        var favorites = Favorites.load(from: url)
        XCTAssertEqual(favorites.paths, [])
        let aside = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: directory.path).first { $0.hasPrefix("favorites.corrupt-") })
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent(aside), encoding: .utf8), "{broken")
        favorites.add("/a")
        favorites.save(to: url)
        XCTAssertEqual(Favorites.load(from: url).paths, ["/a"])
    }

    /// For renaming folders: the path itself and the paths inside it.
    func testReplacingAPath() {
        var favorites = Favorites(paths: ["/a/b", "/a/b/c", "/a/bc", "/d"])
        XCTAssertTrue(favorites.replace("/a/b", with: "/a/new"))
        XCTAssertEqual(favorites.paths, ["/a/new", "/a/new/c", "/a/bc", "/d"])
        XCTAssertFalse(favorites.replace("/x", with: "/y"))
        XCTAssertTrue(favorites.replace("/d", with: "/a/bc"))
        XCTAssertEqual(favorites.paths, ["/a/new", "/a/new/c", "/a/bc"], "no folder twice")
    }

    // MARK: Settings

    func testViewSettings() throws {
        func load(_ json: String) throws -> AppSettings { try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8)) }
        var s = try load("{}")
        XCTAssertEqual(s.treeSort, .name)
        XCTAssertEqual(s.treeColumns, [])
        s = try load(#"{"treeSort":"size","treeColumns":["size","nonsense","created","size"]}"#)
        XCTAssertEqual(s.treeSort, .size)
        XCTAssertEqual(s.treeColumns, [.created, .size])
        s = try load(#"{"treeSort":"color","treeColumns":5,"treePageSize":20}"#)
        XCTAssertEqual(s.treeSort, .name)
        XCTAssertEqual(s.treeColumns, [])
        XCTAssertEqual(s.treePageSize, 20)
        s.treeColumns = [.modified]
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s)), s)
    }
}
