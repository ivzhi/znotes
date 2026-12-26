import XCTest
@testable import ZNotesCore

/// Renaming on the disk, paths that follow, and the journal after a crash.
final class FileRenameTests: XCTestCase {
    private var root: String!

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-rename-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        root = try XCTUnwrap(FilePath.real(url.path))
    }

    override func tearDown() {
        chmod(root + "/locked", 0o700)
        try? FileManager.default.removeItem(atPath: root)
    }

    @discardableResult
    private func file(_ name: String, _ text: String = "text") throws -> String {
        try Data(text.utf8).write(to: URL(fileURLWithPath: root + "/" + name))
        return root + "/" + name
    }

    @discardableResult
    private func folder(_ name: String) throws -> String {
        try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
        return root + "/" + name
    }

    @discardableResult
    private func link(_ name: String, to target: String) throws -> String {
        try FileManager.default.createSymbolicLink(atPath: root + "/" + name, withDestinationPath: target)
        return root + "/" + name
    }

    private func names(_ folder: String? = nil) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder ?? root)) ?? []).sorted()
    }

    private func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
    private func entry(_ path: String, _ name: String) throws -> RenamedEntry { try XCTUnwrap(RenamedEntry(path, newName: name)) }

    private func failure(_ rename: () throws -> Void) -> RenameFailure? {
        do { try rename(); return nil } catch { return error as? RenameFailure }
    }

    // MARK: Disk

    func testRename() throws {
        try entry(file("a.txt"), "b.txt").rename()
        try entry(folder("x"), "y").rename()
        XCTAssertEqual(names(), ["b.txt", "y"])
        XCTAssertNil(RenamedEntry(root + "/a.txt", newName: "c.txt"), "nothing is there")
    }

    /// AC-27, in both ways of renaming.
    func testTakenNameIsNotReplaced() throws {
        let a = try file("a.txt", "a"), x = try folder("x")
        try file("b.txt", "b")
        try folder("y")
        try link("gone", to: "nowhere")
        for (path, name) in [(a, "b.txt"), (a, "y"), (a, "gone"), (x, "y"), (x, "b.txt")] {
            let e = try entry(path, name)
            XCTAssertTrue(e.isTaken)
            XCTAssertEqual(failure { try e.rename() }, .taken, name)
            XCTAssertEqual(failure { try e.renameReserving() }, .taken, name)
        }
        XCTAssertEqual(names(), ["a.txt", "b.txt", "gone", "x", "y"])
        XCTAssertEqual([read(a), read(root + "/b.txt")], ["a", "b"])
    }

    func testOnlyTheCaseChanges() throws {
        for reserving in [false, true] {
            for path in [try file("a\(reserving).txt"), try folder("x\(reserving)")] {
                let e = try entry(path, FilePath.name(path).uppercased())
                XCTAssertFalse(e.isTaken)
                if reserving { try e.renameReserving() } else { try e.rename() }
                XCTAssertTrue(names().contains(FilePath.name(path).uppercased()), "\(names())")
            }
        }
    }

    /// Another name of the same file is a taken name.
    func testHardLink() throws {
        let a = try file("a.txt")
        XCTAssertEqual(Darwin.link(a, root + "/b.txt"), 0)
        let e = try entry(a, "b.txt")
        XCTAssertTrue(e.isTaken)
        XCTAssertEqual(failure { try e.rename() }, .taken)
        XCTAssertEqual(names(), ["a.txt", "b.txt"])
    }

    func testReservation() throws {
        var during: [String] = []
        try entry(file("a.txt", "a"), "b.txt").renameReserving { during = self.names() }
        XCTAssertEqual(during, ["a.txt", "b.txt"])
        XCTAssertEqual(names(), ["b.txt"])
        XCTAssertEqual(read(root + "/b.txt"), "a")
        // The file goes away in between: the reserved name does not stay.
        let c = try file("c.txt")
        XCTAssertEqual(failure { try entry(c, "d.txt").renameReserving { unlink(c) } }, .gone)
        XCTAssertEqual(names(), ["b.txt"])
    }

    func testReasons() throws {
        let locked = try folder("locked"), a = try file("locked/a.txt")
        chmod(locked, 0o500)
        XCTAssertEqual(failure { try entry(a, "b.txt").rename() }, .noAccess)
        XCTAssertEqual(failure { try entry(file("a.txt"), String(repeating: "n", count: 300)).rename() }, .nameTooLong)
    }

    /// A real exFAT disk: there is no `RENAME_EXCL` there.
    func testExFAT() throws {
        func hdiutil(_ arguments: String...) throws -> Bool {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            p.arguments = arguments
            (p.standardOutput, p.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        }
        let image = root + "/disk.dmg", mount = try folder("disk")
        guard try hdiutil("create", "-size", "10m", "-fs", "ExFAT", "-volname", "ZNRENAME", image),
              try hdiutil("attach", image, "-nobrowse", "-mountpoint", mount) else { throw XCTSkip("no exFAT disk image here") }
        defer { _ = try? hdiutil("detach", mount, "-force") }
        let a = try file("disk/a.txt", "a"), b = try file("disk/b.txt", "b"), x = try folder("disk/x")
        try file("disk/x/in.txt")
        try file("disk/empty", "")
        try XCTSkipIf(renamex_np(a, mount + "/c.txt", UInt32(RENAME_EXCL)) == 0, "this macOS renames on exFAT without replacing")
        let e = try entry(a, "b.txt")
        XCTAssertTrue(e.mayLeaveReservation)
        XCTAssertEqual(failure { try e.rename() }, .taken)
        XCTAssertEqual([read(a), read(b)], ["a", "b"])
        XCTAssertEqual(failure { try entry(a, "empty").rename() }, .taken, "an empty file is somebody's too")
        try entry(a, "A.txt").rename()
        try entry(x, "X").rename()
        try entry(mount + "/X", "y").rename()
        try entry(b, "c.txt").rename()
        XCTAssertEqual(names(mount).filter { !$0.hasPrefix(".") }, ["A.txt", "c.txt", "empty", "y"])
        XCTAssertEqual([read(mount + "/A.txt"), read(mount + "/c.txt"), read(mount + "/y/in.txt")], ["a", "b", "text"])
    }

    // MARK: Paths that follow

    private func follow(_ path: String, _ e: RenamedEntry) -> Follower? { Follower(path, e) }

    func testPathsOfAFolder() throws {
        let x = try folder("x"), deep = try folder("x/deep"), a = try file("x/deep/a.txt"), other = try file("xa.txt")
        let alias = try link("alias", to: "x"), inside = try file("x/b.txt"), out = try link("x/out", to: other)
        let e = try entry(x, "y")
        let paths = [x, deep, a, alias + "/b.txt", x.uppercased() + "/b.txt", x + "/missing/c.txt", out, inside]
        let followers = paths.map { follow($0, e) }
        XCTAssertNil(follow(other, e))
        XCTAssertNil(follow(root, e))
        try e.rename()
        let y = root + "/y"
        XCTAssertEqual(followers[0]?.newPath(), y)
        XCTAssertEqual(followers[1]?.newPath(), y + "/deep")
        XCTAssertEqual(followers[2]?.newPath(), y + "/deep/a.txt")
        XCTAssertEqual(followers[3]?.newPath(), URL(fileURLWithPath: y + "/b.txt").standardizedFileURL.path, "the link leads nowhere")
        XCTAssertEqual(followers[4]?.newPath(), root.uppercased() + "/y/b.txt")
        XCTAssertEqual(followers[5]?.newPath(), y + "/missing/c.txt", "a file that was deleted")
        XCTAssertEqual(followers[6]?.newPath(), y + "/out", "a link inside leads where it did")
    }

    /// `/tmp` is a link to `/private/tmp`: the path keeps the way it is written.
    func testPathThroughTmp() throws {
        let name = "znotes-rename-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: "/private/tmp/\(name)", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: "/private/tmp/\(name)-new") }
        let e = try entry("/private/tmp/" + name, name + "-new"), follower = try XCTUnwrap(follow("/tmp/\(name)/a.txt", e))
        try e.rename()
        XCTAssertEqual(follower.newPath(), "/tmp/\(name)-new/a.txt")
    }

    func testLinks() throws {
        let a = try file("a.txt"), first = try link("first", to: "a.txt"), second = try link("second", to: first)
        // A link is renamed itself; what it points to stays.
        var e = try entry(first, "renamed")
        XCTAssertNil(follow(a, e))
        var followers = [first, second].map { follow($0, e) }
        try e.rename()
        XCTAssertEqual(names(), ["a.txt", "renamed", "second"])
        XCTAssertEqual(followers[0]?.newPath(), root + "/renamed")
        let real = URL(fileURLWithPath: a).standardizedFileURL.path
        XCTAssertEqual(followers[1]?.newPath(), real, "broken by the renaming: on to the file itself")
        // The file behind a link.
        e = try entry(a, "b.txt")
        followers = [follow(root + "/renamed", e)]
        try e.rename()
        XCTAssertEqual(followers[0]?.newPath(), URL(fileURLWithPath: root + "/b.txt").standardizedFileURL.path)
        try link("loop", to: "loop")
        XCTAssertNil(follow(root + "/loop", try entry(root + "/b.txt", "c.txt")))
    }

    func testOnlyTheCaseChangesBehindALink() throws {
        let a = try file("a.txt"), l = try link("link", to: "a.txt"), e = try entry(a, "A.txt")
        let followers = [follow(a, e), follow(l, e)]
        try e.rename()
        XCTAssertEqual(followers[0]?.newPath(), root + "/A.txt")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: a), "the disk tells the case")
        XCTAssertNil(followers[1]?.newPath(), "the link still leads there")
    }

    // MARK: Journal

    private func journal() throws -> MoveJournal { MoveJournal(directory: URL(fileURLWithPath: try folder("session"))) }
    private func isWritten() -> Bool { FileManager.default.fileExists(atPath: root + "/session/moves.json") }

    private func begin(_ e: RenamedEntry, _ paths: String...) throws {
        try journal().begin(MoveRecord(e, followers: paths.compactMap { Follower($0, e) }))
        XCTAssertTrue(isWritten())
    }

    func testCrashBeforeTheRenaming() throws {
        let a = try file("a.txt")
        try begin(entry(a, "b.txt"), a)
        XCTAssertNil(try journal().recover())
        XCTAssertFalse(isWritten())
    }

    func testCrashAfterTheRenaming() throws {
        for (old, new) in [("a.txt", "b.txt"), ("c.txt", "C.txt")] {
            let a = try file(old), e = try entry(a, new)
            try begin(e, a)
            try e.rename()
            for _ in 0..<2 { // the next launch was killed too
                let found = try XCTUnwrap(journal().recover())
                XCTAssertEqual(found.paths, [a: root + "/" + new])
                XCTAssertTrue(isWritten(), "until the session is written")
            }
            let journal = try journal(), id = try XCTUnwrap(journal.recover()).id
            journal.finish(UUID())
            XCTAssertTrue(isWritten(), "another renaming")
            journal.finish(id)
            XCTAssertFalse(isWritten())
        }
    }

    /// Another program made a new file at the old place, or saved the renamed one in its own way.
    func testFilesChangedAfterTheCrash() throws {
        let a = try file("a.txt"), e = try entry(a, "b.txt")
        try begin(e, a)
        try e.rename()
        try file("a.txt", "new")
        XCTAssertEqual(try journal().recover()?.paths, [a: root + "/b.txt"])
        unlink(a)
        try AtomicFile.write(Data("saved".utf8), to: URL(fileURLWithPath: root + "/b.txt"))
        XCTAssertEqual(try journal().recover()?.paths, [a: root + "/b.txt"])
    }

    func testReservationIsRemovedAfterACrash() throws {
        let a = try file("a.txt", ""), e = try entry(a, "b.txt")
        // As on a disk that needs it.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(MoveRecord(e, followers: []))) as? [String: Any])
        for (text, left) in [("", ["a.txt", "session"]), ("somebody's", ["a.txt", "b.txt", "session"])] {
            try file("b.txt", text)
            json["mayLeaveReservation"] = true
            try folder("session")
            try JSONSerialization.data(withJSONObject: json).write(to: URL(fileURLWithPath: root + "/session/moves.json"))
            XCTAssertNil(try journal().recover())
            XCTAssertEqual(names(), left)
        }
    }

    func testDamagedAndUnfinishedJournal() throws {
        try folder("session")
        try file("session/moves.json", "{broken")
        XCTAssertNil(try journal().recover())
        XCTAssertFalse(isWritten())
        let a = try file("a.txt"), journal = try journal(), record = MoveRecord(try entry(a, "b.txt"), followers: [])
        try journal.begin(record)
        XCTAssertThrowsError(try journal.begin(record)) { XCTAssertTrue($0 is MoveJournal.Unfinished) }
    }

    // MARK: What follows

    func testSessionAndRecentFiles() {
        var state = SessionState(windows: [WindowState(tabs: [TabState(filePath: "/x/a"), TabState(filePath: "/b"), TabState()],
                                                       tree: TreeState(expanded: ["/x", "/z"]))])
        state.follow(["/x/a": "/y/a", "/x": "/y"])
        XCTAssertEqual(state.windows[0].tabs.map(\.filePath), ["/y/a", "/b", nil])
        XCTAssertEqual(state.windows[0].tree?.expanded, ["/y", "/z"])
        var recent = RecentFiles(paths: ["/a", "/b", "/c"])
        XCTAssertFalse(recent.follow(["/x": "/y"]))
        XCTAssertTrue(recent.follow(["/a": "/c"]))
        XCTAssertEqual(recent.paths, ["/c", "/b"])
    }

    func testTreeKeepsWhatItKnows() {
        let model = TreeModel(expanded: ["/x", "/x/in"], pageSize: 10)
        model.setListing(DirectoryListing(path: "/", entries: [FileEntry(name: "x", kind: .folder), FileEntry(name: "z", kind: .folder)]))
        model.setListing(DirectoryListing(path: "/x", entries: [FileEntry(name: "in", kind: .folder)]))
        model.setListing(DirectoryListing(path: "/x/in", entries: (0..<25).map { FileEntry(name: "f\($0)", kind: .file) }))
        _ = model.setOpen(["/x/in/f20": true])
        model.setPage(1, of: .files, in: "/x/in")
        let before = model.rows(in: "/x/in").count
        model.rename("/x", to: "/zz")
        XCTAssertEqual(model.expanded, ["/zz", "/zz/in"])
        XCTAssertEqual(model.rows(in: "/").map(\.key), ["/z", "/zz"])
        XCTAssertEqual(model.shownFolders, ["/", "/zz", "/zz/in"])
        XCTAssertEqual(model.rows(in: "/zz/in").count, before)
        XCTAssertTrue(model.rows(in: "/zz/in").last?.key.hasPrefix("/zz/in") == true)
        XCTAssertNil(model.listing(of: "/x"))
        model.setPage(0, of: .files, in: "/zz/in")
        XCTAssertEqual(model.rows(in: "/zz/in").first, .entry(path: "/zz/in/f20", FileEntry(name: "f20", kind: .file), .unsaved))
        model.rename("/zz/in/f20", to: "/zz/in/.f20")
        XCTAssertEqual(model.rows(in: "/zz/in").first?.key, "/zz/in/.f20", "open: shown though it is hidden")
    }

    /// The tree is on its way to a file and waits for a folder to be read.
    func testTreeStillGoesWhereItWasGoing() {
        for (goal, folder) in [("/x/in/a", "/y/in"), ("/z/a", "/z")] {
            let model = TreeModel(expanded: [], pageSize: 10)
            model.setListing(DirectoryListing(path: "/", entries: [FileEntry(name: "x", kind: .folder), FileEntry(name: "z", kind: .folder)]))
            model.setListing(DirectoryListing(path: "/x", entries: [FileEntry(name: "in", kind: .folder)]))
            _ = model.reveal(goal)
            model.rename("/x", to: "/y")
            XCTAssertTrue(model.isRevealing)
            guard case .read(folder) = model.continueReveal() else { XCTFail(goal); continue }
            model.setListing(DirectoryListing(path: folder, entries: [FileEntry(name: "a", kind: .file)]))
            guard case .done(folder + "/a") = model.continueReveal() else { XCTFail(goal); continue }
        }
    }
}
