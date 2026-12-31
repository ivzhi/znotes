import XCTest
@testable import ZNotesCore

/// `DirectoryListing` and `FolderMonitor` on a real disk.
final class FolderReadingTests: XCTestCase {
    private var root: String!

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("zn-folders-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        root = try XCTUnwrap(FilePath.real(url.path))
    }

    override func tearDown() {
        chmod(root + "/locked", 0o700)
        try? FileManager.default.removeItem(atPath: root)
    }

    private func file(_ name: String, _ text: String = "") throws { try Data(text.utf8).write(to: URL(fileURLWithPath: root + "/" + name)) }
    private func folder(_ name: String) throws { try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true) }
    private func link(_ name: String, to target: String) { XCTAssertEqual(symlink(target, root + "/" + name), 0) }

    private func waitUntil(_ what: String, _ timeout: TimeInterval = 10, line: UInt = #line, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(condition(), what, line: line)
    }

    // MARK: Listing

    func testKindsLinksAndHiddenFiles() throws {
        try file("text.txt", "12345")
        try file(".dot")
        try file("flagged")
        XCTAssertEqual(chflags(root + "/flagged", UInt32(UF_HIDDEN)), 0)
        try folder("folder")
        try file("имя с пробелом é.txt")
        XCTAssertEqual(mkfifo(root + "/pipe", 0o600), 0)
        link("to-file", to: "text.txt")
        link("to-folder", to: root + "/folder")
        link("to-itself", to: "to-itself")
        link("to-nothing", to: "gone")
        let l = DirectoryListing.read(root)
        XCTAssertNil(l.failure)
        XCTAssertEqual(l.realPath, root)
        XCTAssertEqual(l.folders.map(\.name), ["folder", "to-folder"])
        let files = Dictionary(uniqueKeysWithValues: l.files.map { ($0.name, $0) })
        XCTAssertEqual(files.count, 8)
        XCTAssertEqual(files["text.txt"]?.kind, .file)
        XCTAssertEqual(files["text.txt"]?.size, 5)
        XCTAssertEqual(try XCTUnwrap(files["text.txt"]?.modified), Date().timeIntervalSince1970, accuracy: 60)
        XCTAssertEqual(try XCTUnwrap(files["text.txt"]?.created), Date().timeIntervalSince1970, accuracy: 60)
        XCTAssertNotNil(files["имя с пробелом é.txt"])
        XCTAssertEqual(files["pipe"]?.kind, .other)
        XCTAssertEqual(files["to-file"]?.kind, .file)
        XCTAssertEqual(files["to-file"]?.linkTarget, "text.txt")
        XCTAssertEqual(files["to-file"]?.linkedPath, root + "/text.txt")
        XCTAssertEqual(files["to-file"]?.size, 5)
        XCTAssertEqual(l.folders[1].linkedPath, root + "/folder")
        for name in ["to-itself", "to-nothing"] {
            XCTAssertEqual(files[name]?.kind, .other, name)
            XCTAssertTrue(files[name]?.isLink == true && files[name]?.linkedPath == nil, name)
        }
        XCTAssertEqual(Set(l.files.filter(\.isHidden).map(\.name)), [".dot", "flagged"])
    }

    /// FR-17, and a folder that is not there.
    func testFailures() throws {
        try folder("locked")
        chmod(root + "/locked", 0)
        XCTAssertEqual(DirectoryListing.read(root + "/locked").failure, .noAccess)
        XCTAssertEqual(DirectoryListing.read(root + "/gone").failure, .missing)
        try file("a")
        XCTAssertEqual(DirectoryListing.read(root + "/a").failure, .missing)
        XCTAssertNil(DirectoryListing.read(root).failure)
    }

    func testRootHasTheMountPointAndTheHiddenLink() {
        let l = DirectoryListing.read("/")
        XCTAssertEqual(l.folders.first { $0.name == "tmp" }?.linkedPath, "/private/tmp")
        XCTAssertEqual(l.folders.first { $0.name == "tmp" }?.isHidden, true)
        XCTAssertEqual(l.folders.first { $0.name == "Users" }?.isHidden, false)
        XCTAssertNil(DirectoryListing.read("/Volumes").failure)
    }

    func testPaths() {
        XCTAssertEqual(FilePath.join("/", "a"), "/a")
        XCTAssertEqual(FilePath.join("/a", "b"), "/a/b")
        XCTAssertEqual(FilePath.parent("/a/b"), "/a")
        XCTAssertEqual(FilePath.parent("/a"), "/")
        XCTAssertEqual(FilePath.name("/a/b"), "b")
        // A slash is a slash whatever follows it, and a long name takes no time.
        XCTAssertEqual(FilePath.parent("/a/\u{301}b"), "/a")
        XCTAssertEqual(FilePath.name("/a/\u{301}b").unicodeScalars.count, 2)
        let flags = String(repeating: "\u{1F1E6}", count: 30_000), start = Date()
        XCTAssertEqual(FilePath.parent("/a/" + flags), "/a")
        XCTAssertEqual(FilePath.name("/a/" + flags).utf16.count, flags.utf16.count)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertTrue(FilePath.isInside("/a/b", "/a"))
        XCTAssertTrue(FilePath.isInside("/a", "/"))
        XCTAssertFalse(FilePath.isInside("/ab", "/a"))
    }

    // MARK: Monitor

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        func add(_ path: String) { lock.withLock { paths.append(path) } }
        var all: [String] { lock.withLock { paths } }
    }

    /// AC-9: a new file is seen within 2 s; and the folder is read before anything changes only once.
    func testChangesInAShownFolder() throws {
        let monitor = FolderMonitor()
        var last: DirectoryListing?
        monitor.onListing = { last = $0 }
        monitor.show([root])
        waitUntil("the first listing") { last != nil }
        XCTAssertEqual(monitor.watchedPaths, [root])
        for i in 0..<3 {
            let at = Date()
            try file("new\(i)")
            waitUntil("the new file", 2) { last!.files.count == i + 1 }
            XCTAssertLessThan(Date().timeIntervalSince(at), 2)
        }
        try FileManager.default.removeItem(atPath: root + "/new0")
        waitUntil("the deleted file", 2) { last!.files.count == 2 }
        monitor.stop()
        XCTAssertEqual(monitor.watchedPaths, [])
        let reads = monitor.readPaths.count
        try file("unseen")
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        XCTAssertEqual(monitor.readPaths.count, reads, "not shown: not read")
    }

    /// The folder is replaced by another one with the same name.
    func testFolderIsReplaced() throws {
        try folder("a")
        try folder("b")
        try file("b/inside")
        let monitor = FolderMonitor(), a = root + "/a"
        var last: DirectoryListing?
        monitor.onListing = { last = $0 }
        monitor.show([a])
        waitUntil("the first listing") { last != nil }
        try FileManager.default.removeItem(atPath: a)
        XCTAssertEqual(rename(root + "/b", a), 0)
        waitUntil("the other folder") { last!.files.map(\.name) == ["inside"] }
        try file("a/second")
        waitUntil("it is watched too") { last!.files.count == 2 }
        monitor.stop()
    }

    func testOnlyTheLastFoldersAreWatched() throws {
        let paths = try (0..<70).map { i in try folder("d\(i)"); return root + "/d\(i)" }
        let monitor = FolderMonitor()
        var seen = Set<String>()
        monitor.onListing = { seen.insert($0.path) }
        monitor.show(paths)
        waitUntil("all are read") { seen.count == 70 }
        XCTAssertEqual(monitor.watchedPaths, Set(paths.suffix(FolderWatches.limit)))
        // One of the watched ones is collapsed: its place is taken by one that has not been watched.
        monitor.show(paths.dropLast())
        waitUntil("the place is taken") { monitor.watchedPaths == Set(paths.dropLast().suffix(FolderWatches.limit)) }
        // The others: when the user comes back to znotes.
        try file("d0/x")
        seen = []
        var files = 0
        monitor.onListing = { if $0.path == paths[0] { files = $0.files.count } }
        monitor.show([root] + paths.dropLast())
        monitor.refresh()
        waitUntil("the new file") { files == 1 }
        monitor.stop()
    }

    /// The limit is for the whole app: with one for each window, the file descriptors run out and nothing can be saved.
    func testWindowsShareTheLimit() throws {
        let paths = try (0..<200).map { i in try folder("d\(i)"); return root + "/d\(i)" }
        let common = Array(paths.suffix(10)), watches = FolderWatches()
        func descriptors() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
        let before = descriptors()
        var windows = (0..<4).map { _ in FolderMonitor(watches: watches) }
        var seen = Array(repeating: Set<String>(), count: 4)
        for (i, w) in windows.enumerated() {
            w.onListing = { seen[i].insert($0.path) }
            w.show(Array(paths[i * 45..<i * 45 + 45]) + common)
        }
        waitUntil("all are read") { seen.allSatisfy { $0.count == 55 } && watches.paths.count == FolderWatches.limit }
        XCTAssertEqual(windows[3].watchedPaths, Set(paths[135..<180] + common), "the last expanded ones, each once")
        waitUntil("no more descriptors than watches") { descriptors() - before <= FolderWatches.limit + 5 }
        // A folder of two windows: both see the change.
        seen = Array(repeating: [], count: 4)
        try file("d199/x")
        waitUntil("every window") { seen.allSatisfy { $0.contains(common[9]) } }
        // A closed window gives its places to the others.
        windows[3].stop()
        windows.removeLast()
        waitUntil("the places are taken") { watches.paths == Set(paths[81..<135] + common) }
        windows = []
        waitUntil("nothing is watched") { watches.paths.isEmpty && descriptors() - before <= 5 }
    }

    /// A place gets free while the folder that takes it is being read without a watch: it is watched after that.
    func testPlaceGetsFreeDuringAReading() throws {
        let paths = try (0..<FolderWatches.limit).map { i in try folder("d\(i)"); return root + "/d\(i)" }
        try folder("waits")
        let waits = root + "/waits", watches = FolderWatches(), release = DispatchSemaphore(value: 0), blocks = Log()
        let window = FolderMonitor(watches: watches) { path in
            if !blocks.all.isEmpty { release.wait() }
            return DirectoryListing.read(path)
        }
        let other = FolderMonitor(watches: watches)
        var listings = 0
        window.onListing = { _ in listings += 1 }
        window.show([waits])
        waitUntil("it is watched") { watches.paths == [waits] && listings == 1 }
        other.show(paths)
        waitUntil("the other window has all places") { watches.paths == Set(paths) }
        blocks.add("now")
        window.reload(waits)
        other.stop()
        release.signal()
        release.signal() // for the reading with the watch
        waitUntil("the place is taken") { watches.paths == [waits] }
        window.stop()
    }

    /// A disk that does not answer: other folders are read, its own ones are not asked one after another.
    func testFolderThatDoesNotAnswer() throws {
        for name in ["dead", "dead/a", "dead/b", "live"] { try folder(name) }
        let dead = root + "/dead", all: [String] = [root, dead, dead + "/a", dead + "/b", root + "/live"]
        let release = DispatchSemaphore(value: 0), log = Log(), blocks = Log()
        let monitor = FolderMonitor { path in
            log.add(path)
            if path == dead, !blocks.all.isEmpty { release.wait() }
            return DirectoryListing.read(path)
        }
        var seen: [String] = [], slow: [String] = []
        monitor.onListing = { seen.append($0.path) }
        monitor.onSlow = { slow.append($0) }
        monitor.show(all)
        waitUntil("all are read") { seen.count == 5 }
        blocks.add("now")
        seen = []
        let before = log.all.count
        monitor.refresh()
        waitUntil("the others") { Set(seen) == [self.root, self.root + "/live"] }
        waitUntil("it is slow") { slow == [dead] }
        XCTAssertEqual(Set(log.all.dropFirst(before)), [root, dead, root + "/live"])
        monitor.refresh()
        waitUntil("again") { seen.count == 4 }
        XCTAssertEqual(log.all.dropFirst(before).filter { $0 == dead }.count, 1, "one thread waits for it")
        (0..<5).forEach { _ in release.signal() }
        waitUntil("it answers") { Set(seen) == Set(all) }
        monitor.stop()
    }

    /// The time of a reading that is over does not count for the next one of the same folder.
    func testSlowReadingIsReportedOnceAndNotTooEarly() throws {
        let release = DispatchSemaphore(value: 0), blocks = Log()
        let monitor = FolderMonitor { path in
            if !blocks.all.isEmpty { release.wait() }
            return DirectoryListing.read(path)
        }
        var seen = 0, slow: [Date] = []
        monitor.onListing = { _ in seen += 1 }
        monitor.onSlow = { _ in slow.append(Date()) }
        monitor.show([root])
        waitUntil("the first reading") { seen == 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(FolderMonitor.slowDelay / 2))
        blocks.add("now")
        let start = Date()
        monitor.refresh()
        waitUntil("it is slow") { !slow.isEmpty }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(slow.first).timeIntervalSince(start), FolderMonitor.slowDelay)
        RunLoop.main.run(until: Date().addingTimeInterval(FolderMonitor.slowDelay * 1.5))
        XCTAssertEqual(slow.count, 1)
        release.signal()
        waitUntil("it answers") { seen == 2 }
        monitor.stop()
    }

    /// NFR-2: while the disk is asked for names, dates and sizes, the main thread goes on. The disk answers only after the
    /// main thread has done something else, so no clock is needed.
    func testMainThreadDoesNotWaitForTheDisk() throws {
        try file("a")
        let waited = Log()
        @Sendable func ask(_ what: String) {
            let turn = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { turn.signal() }
            // The time limit only ends the test when the main thread is the one that waits here.
            if Thread.isMainThread || turn.wait(timeout: .now() + 30) != .success { waited.add(what) }
        }
        let monitor = FolderMonitor(read: { path in
            ask("names")
            return DirectoryListing.read(path)
        }, changedStats: { entries, _ in
            ask("sizes")
            return [entries[0].name: FileStat(created: 1, modified: 2, size: 3)]
        })
        var listing: DirectoryListing?, stats: [String: FileStat]?
        monitor.onListing = { listing = $0 }
        monitor.onStats = { stats = $1 }
        monitor.show([root])
        waitUntil("the names") { listing != nil }
        monitor.check(root, try XCTUnwrap(listing).files)
        waitUntil("the sizes") { stats?["a"]?.size == 3 }
        XCTAssertEqual(waited.all, [], "asked on the main thread")
        monitor.stop()
    }

    /// NFR-2: the main thread does not wait while a big folder is read and sorted.
    func testBigFolder() throws {
        for i in 0..<10_000 { XCTAssertTrue(FileManager.default.createFile(atPath: root + "/file \(i).txt", contents: nil)) }
        let monitor = FolderMonitor()
        var last: DirectoryListing?
        monitor.onListing = { last = $0 }
        let start = Date()
        monitor.show([root])
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.05)
        waitUntil("the listing") { last != nil }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3) // 1 s in a release build
        XCTAssertEqual(last?.files.count, 10_000)
        XCTAssertEqual(last?.files[2].name, "file 2.txt")
        monitor.stop()
    }
}
