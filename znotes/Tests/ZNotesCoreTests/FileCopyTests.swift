import XCTest
@testable import ZNotesCore

/// Copies made under a temporary name, and what the journal does with them after a crash.
final class FileCopyTests: XCTestCase {
    private var root: String!
    private var temporary: String { root + "/.znotes-test.tmp" }

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-copy-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("x"), withIntermediateDirectories: true)
        root = try XCTUnwrap(FilePath.real(url.path))
    }

    override func tearDown() {
        for name in names() { lchflags(root + "/" + name, 0) }
        try? FileManager.default.removeItem(atPath: root)
    }

    @discardableResult
    private func file(_ name: String, _ text: String = "text") throws -> String {
        try Data(text.utf8).write(to: URL(fileURLWithPath: root + "/" + name))
        return root + "/" + name
    }

    private func names(_ folder: String? = nil) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder ?? root)) ?? []).sorted()
    }

    private func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
    private func exists(_ path: String) -> Bool { FileCopy.isTaken(path) }

    private func failure(_ copy: () throws -> Void) -> CopyFailure? {
        do { try copy(); return nil } catch { return error as? CopyFailure }
    }

    // MARK: Copying

    func testCopyHasTheAttributes() throws {
        let a = try file("a.txt"), born = Date(timeIntervalSince1970: 1_000_000_000), changed = Date(timeIntervalSince1970: 1_100_000_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o640, .creationDate: born, .modificationDate: changed], ofItemAtPath: a)
        XCTAssertEqual(setxattr(a, "dev.znotes.test", "1", 1, 0, 0), 0)
        let control = CopyControl()
        let versions = try XCTUnwrap(FileCopy.copy(a, to: temporary, fullSync: true, control: control))
        XCTAssertEqual(versions.source, FileFingerprint.of(URL(fileURLWithPath: a)))
        XCTAssertEqual(versions.copy, FileFingerprint.of(URL(fileURLWithPath: temporary)))
        XCTAssertEqual(read(temporary), "text")
        let info = try FileManager.default.attributesOfItem(atPath: temporary)
        XCTAssertEqual(info[.posixPermissions] as? Int, 0o640)
        XCTAssertEqual(info[.creationDate] as? Date, born)
        XCTAssertEqual(info[.modificationDate] as? Date, changed)
        XCTAssertEqual(getxattr(temporary, "dev.znotes.test", nil, 0, 0, 0), 1)
    }

    /// A locked file is copied; the copy is not locked, or it would not get its name.
    func testLockedFile() throws {
        let a = try file("a.txt")
        lchflags(a, UInt32(UF_IMMUTABLE))
        _ = try FileCopy.copy(a, to: temporary, fullSync: false, control: CopyControl())
        try FileCopy.place(temporary, at: root + "/b.txt")
        XCTAssertEqual(read(root + "/b.txt"), "text")
    }

    func testLinkIsCopiedItself() throws {
        try file("a.txt")
        for target in ["a.txt", "nowhere"] {
            try? FileManager.default.removeItem(atPath: root + "/link")
            try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: target)
            XCTAssertNil(try FileCopy.copy(root + "/link", to: temporary, fullSync: true, control: CopyControl()))
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: temporary), target)
            unlink(temporary)
        }
    }

    func testFailuresLeaveNothing() throws {
        let a = try file("a.txt")
        func copy(_ from: String, _ to: String) -> CopyFailure? { failure { _ = try FileCopy.copy(from, to: to, fullSync: false, control: CopyControl()) } }
        XCTAssertEqual(copy(root + "/gone", temporary), .read(.gone))
        XCTAssertEqual(copy(root + "/x", temporary), .notAFile)
        mkfifo(root + "/pipe", 0o600)
        XCTAssertEqual(copy(root + "/pipe", temporary), .notAFile)
        chmod(a, 0)
        XCTAssertEqual(copy(a, temporary), .read(.noAccess))
        chmod(a, 0o600)
        chmod(root + "/x", 0o500)
        XCTAssertEqual(copy(a, root + "/x/.tmp"), .write(.noAccess))
        chmod(root + "/x", 0o700)
        let stopped = CopyControl()
        stopped.stop()
        XCTAssertEqual(failure { _ = try FileCopy.copy(a, to: temporary, fullSync: false, control: stopped) }, .stopped)
        XCTAssertFalse(exists(temporary))
    }

    /// The whole way to a real exFAT disk: stopping in the middle, no room, a file that keeps changing, dates.
    func testAnotherDisk() throws {
        let mount = root + "/disk"
        try FileManager.default.createDirectory(atPath: mount, withIntermediateDirectories: true)
        let disk = try DiskImage(at: mount)
        defer { disk.detach() }
        let to = FileCopy.temporaryPath(for: mount + "/a.txt")
        func copy(_ from: String, _ control: CopyControl = CopyControl()) -> CopyFailure? {
            failure { _ = try FileCopy.copy(from, to: to, fullSync: true, control: control) }
        }
        let big = try file("big.txt", String(repeating: "0123456789abcdef", count: 1 << 20)) // 16 MB for a 10 MB disk
        XCTAssertEqual(copy(big), .diskFull)
        XCTAssertFalse(exists(to))
        XCTAssertEqual(failure { try FileCopy.write(Data(count: 16 << 20), attributesOf: big, to: to) }, .diskFull)
        XCTAssertFalse(exists(to))

        let stopping = CopyControl()
        stopping.onProgress = { stopping.stop() }
        XCTAssertEqual(copy(big, stopping), .stopped)
        XCTAssertGreaterThan(stopping.copiedBytes, 0)
        XCTAssertLessThan(stopping.copiedBytes, 10 << 20)
        XCTAssertFalse(exists(to))

        let log = try file("log.txt", String(repeating: "x", count: 3 << 20)), changing = CopyControl()
        var passes = 0, last: Int64 = .max
        changing.onProgress = {
            defer { last = changing.copiedBytes }
            guard changing.copiedBytes < last else { return } // another pass has begun
            passes += 1
            let h = FileHandle(forWritingAtPath: log)!
            h.seekToEndOfFile()
            h.write(Data("more".utf8))
            try? h.close()
        }
        XCTAssertEqual(copy(log, changing), .changing)
        XCTAssertEqual(passes, FileCopy.attempts)
        XCTAssertFalse(exists(to))
        // Once is not always.
        passes = 0
        let once = CopyControl()
        once.onProgress = {
            passes += 1
            if passes == 1 { try? Data("new".utf8).write(to: URL(fileURLWithPath: log)) }
        }
        XCTAssertNil(copy(log, once))
        XCTAssertEqual(read(to), "new")
        try FileCopy.place(to, at: mount + "/a.txt")
        XCTAssertEqual(names(mount).filter { !$0.hasPrefix(".") }, ["a.txt"])
        XCTAssertEqual(failure { try FileCopy.write(Data("text".utf8), attributesOf: log, to: to) }, nil)
        XCTAssertThrowsError(try FileCopy.place(to, at: mount + "/a.txt")) { XCTAssertEqual($0 as? RenameFailure, .taken) }
        XCTAssertEqual([read(to), read(mount + "/a.txt")], ["text", "new"])
    }

    func testOtherTextWithTheAttributesOfTheFile() throws {
        let a = try file("a.txt")
        chmod(a, 0o640)
        XCTAssertEqual(setxattr(a, "dev.znotes.test", "1", 1, 0, 0), 0)
        try FileCopy.write(Data("other".utf8), attributesOf: a, to: temporary)
        XCTAssertEqual([read(a), read(temporary)], ["text", "other"])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: temporary)[.posixPermissions] as? Int, 0o640)
        XCTAssertEqual(getxattr(temporary, "dev.znotes.test", nil, 0, 0, 0), 1)
    }

    func testFreeNames() throws {
        for name in ["a.txt", "a 2.txt", "README", ".zshrc", "b copy.txt"] { try file(name) }
        try FileManager.default.createSymbolicLink(atPath: root + "/a 3.txt", withDestinationPath: "nowhere")
        XCTAssertEqual(FileCopy.freeName(for: "a.txt", in: root), "a 4.txt")
        XCTAssertEqual(FileCopy.freeName(for: "README", in: root), "README 2")
        XCTAssertEqual(FileCopy.freeName(for: ".zshrc", in: root), ".zshrc 2")
        let word = { $0 + " copy" }
        XCTAssertEqual(FileCopy.freeName(for: "a.txt", in: root, word: word), "a copy.txt")
        XCTAssertEqual(FileCopy.freeName(for: "b.txt", in: root, word: word), "b copy 2.txt")
        XCTAssertTrue(FileCopy.isSameFolder(root, root + "/x/.."))
        XCTAssertFalse(FileCopy.isSameFolder(root, root + "/x"))
    }

    // MARK: Crash

    private var journal: MoveJournal { MoveJournal(directory: URL(fileURLWithPath: root + "/session")) }

    /// A move of a.txt to x/a.txt that goes through a copy, as far as `steps`; then the next launch.
    private func recover(after steps: Int, isCopy: Bool = false) throws -> MoveJournal.Recovered? {
        for f in [root + "/a.txt", root + "/x/a.txt"] { unlink(f) }
        let a = try file("a.txt"), to = root + "/x/a.txt", temporary = FileCopy.temporaryPath(for: to)
        let entry = try XCTUnwrap(RenamedEntry(a, to: to))
        let record = MoveRecord(entry, followers: [try XCTUnwrap(Follower(a, entry))], temporary: temporary, isCopy: isCopy)
        let journal = journal
        try journal.begin(record)
        if steps > 0 {
            let versions = try XCTUnwrap(FileCopy.copy(a, to: temporary, fullSync: true, control: CopyControl()))
            if steps > 1 { try journal.copied(record.id, versions) }
        }
        if steps > 2 { try FileCopy.place(temporary, at: to) }
        if steps > 3 { unlink(a) }
        return self.journal.recover()
    }

    func testCrashOnTheWayToAnotherDisk() throws {
        for steps in 0...3 {
            XCTAssertNil(try recover(after: steps), "\(steps)")
            XCTAssertEqual(read(root + "/a.txt"), "text")
            XCTAssertEqual(names(root + "/x"), steps == 3 ? ["a.txt"] : [], "\(steps): no temporary file")
            XCTAssertFalse(exists(root + "/session/moves.json"))
        }
        let moved = try XCTUnwrap(recover(after: 4))
        XCTAssertEqual(moved.paths, [root + "/a.txt": root + "/x/a.txt"])
        XCTAssertNotNil(moved.versions)
        XCTAssertTrue(exists(root + "/session/moves.json"), "until the session is written")
        for steps in 0...3 {
            XCTAssertNil(try recover(after: steps, isCopy: true))
            XCTAssertEqual(read(root + "/a.txt"), "text")
            XCTAssertEqual(names(root + "/x"), steps == 3 ? ["a.txt"] : [])
        }
    }

    /// The disk has kept that the old file is gone and has forgotten the new name.
    func testPowerCut() throws {
        _ = try recover(after: 0)
        let a = root + "/a.txt", to = root + "/x/a.txt", temporary = FileCopy.temporaryPath(for: to)
        let entry = try XCTUnwrap(RenamedEntry(a, to: to)), journal = journal
        let record = MoveRecord(entry, followers: [try XCTUnwrap(Follower(a, entry))], temporary: temporary)
        try journal.begin(record)
        try journal.copied(record.id, XCTUnwrap(FileCopy.copy(a, to: temporary, fullSync: true, control: CopyControl())))
        unlink(a)
        XCTAssertEqual(self.journal.recover()?.paths, [a: to])
        XCTAssertEqual(read(to), "text")
        XCTAssertEqual(names(root + "/x"), ["a.txt"])
    }

    /// The power went while a file was being replaced on another disk: the replaced file is back, the old one is gone, and
    /// the copy, the only one of its text, gets a name next to it.
    func testPowerCutWhileReplacing() throws {
        let a = try file("a.txt"), to = try file("x/a.txt", "old"), temporary = FileCopy.temporaryPath(for: to)
        let entry = try XCTUnwrap(RenamedEntry(a, to: to)), journal = journal
        let record = MoveRecord(entry, followers: [try XCTUnwrap(Follower(a, entry))], temporary: temporary, replaces: true)
        try journal.begin(record)
        try journal.copied(record.id, XCTUnwrap(FileCopy.copy(a, to: temporary, fullSync: true, control: CopyControl())))
        unlink(a)
        let free = root + "/x/a 2.txt"
        // The second time: znotes was killed before the session was written.
        for _ in 0..<2 {
            XCTAssertEqual(self.journal.recover()?.paths, [a: free])
            XCTAssertEqual([read(free), read(to)], ["text", "old"])
            XCTAssertEqual(names(root + "/x"), ["a 2.txt", "a.txt"])
        }
    }

    /// znotes was killed after the replaced file went to the Trash, or before that: the file that has the name is not touched.
    func testCrashWhileReplacing() throws {
        let a = try file("a.txt"), to = try file("x/a.txt", "")
        let entry = try XCTUnwrap(RenamedEntry(a, to: to))
        try journal.begin(MoveRecord(entry, followers: [], replaces: true))
        XCTAssertNil(journal.recover())
        XCTAssertEqual([read(a), read(to)], ["text", ""])
        let temporary = FileCopy.temporaryPath(for: to)
        try file("x/" + FilePath.name(temporary))
        try journal.begin(MoveRecord(entry, followers: [], temporary: temporary, replaces: true))
        XCTAssertNil(journal.recover())
        XCTAssertEqual([read(a), read(to)], ["text", ""])
        XCTAssertEqual(names(root + "/x"), ["a.txt"])
    }

    func testMoveToAnotherFolder() throws {
        let a = try file("a.txt"), to = root + "/x/a.txt", entry = try XCTUnwrap(RenamedEntry(a, to: to))
        XCTAssertTrue(entry.changesFolder)
        XCTAssertTrue(entry.staysOnDisk)
        XCTAssertFalse(entry.isTaken)
        let follower = try XCTUnwrap(Follower(a, entry))
        try journal.begin(MoveRecord(entry, followers: [follower]))
        try entry.rename()
        XCTAssertEqual(follower.newPath(), to)
        XCTAssertEqual(journal.recover()?.paths, [a: to])
        // Another case and another folder: it is not "only the case".
        let back = try XCTUnwrap(RenamedEntry(to, to: root + "/A.txt"))
        try file("a.txt", "other")
        XCTAssertTrue(back.isTaken)
        XCTAssertThrowsError(try back.rename())
        XCTAssertEqual([read(a), read(to)], ["other", "text"])
    }

    /// Records of the version without moves are still read.
    func testRecordOfThePreviousVersion() throws {
        let a = try file("a.txt"), entry = try XCTUnwrap(RenamedEntry(a, newName: "b.txt"))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(MoveRecord(entry, followers: [Follower(a, entry)!]))) as? [String: Any])
        for key in ["changesFolder", "replaces", "isCopy", "temporary"] { json[key] = nil }
        try FileManager.default.createDirectory(atPath: root + "/session", withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: URL(fileURLWithPath: root + "/session/moves.json"))
        try entry.rename()
        XCTAssertEqual(journal.recover()?.paths, [a: root + "/b.txt"])
    }

    // MARK: Session

    func testSessionFollowsToADiskWithOtherDates() throws {
        let a = try file("a.txt"), b = try file("b.txt", "longer")
        let old = try XCTUnwrap(FileFingerprint.of(URL(fileURLWithPath: a))), new = try XCTUnwrap(FileFingerprint.of(URL(fileURLWithPath: b)))
        var tab = TabState(filePath: a, isDirty: true, hasContent: true), other = TabState(filePath: b, isDirty: true, hasContent: true)
        (tab.fingerprint, other.fingerprint) = (old, old)
        var state = SessionState(windows: [WindowState(tabs: [tab, other])], activeWindowIndex: 0)
        state.follow(MoveJournal.Recovered(id: UUID(), paths: [a: b], versions: (old: old, new: new)))
        XCTAssertEqual(state.windows[0].tabs.map(\.filePath), [b, b])
        XCTAssertEqual(state.windows[0].tabs.map(\.fingerprint), [new, old])
    }

    func testSuggestedNameInTheSession() throws {
        let tab = TabState(isDirty: true, hasContent: true, suggestedName: "a.md")
        let data = try JSONEncoder().encode(tab)
        XCTAssertEqual(try JSONDecoder().decode(TabState.self, from: data).suggestedName, "a.md")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(TabState(untitledNumber: 1)), as: UTF8.self).contains("suggestedName"))
    }
}
