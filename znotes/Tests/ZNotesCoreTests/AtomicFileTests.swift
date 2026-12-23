import XCTest

@testable import ZNotesCore

final class AtomicFileTests: XCTestCase {
    private let fm = FileManager.default
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var file: URL { dir.appendingPathComponent("note") }
    private var link: URL { dir.appendingPathComponent("link") }
    private let old = Data("original".utf8)
    private let new = Data("new".utf8)

    override func setUpWithError() throws {
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        try old.write(to: file)
    }

    override func tearDownWithError() throws {
        chmod(dir.path, 0o700)
        try fm.removeItem(at: dir)
    }

    func testAtomicMetadata() throws {
        let tags = try PropertyListSerialization.data(fromPropertyList: ["Red\n6"], format: .binary, options: 0)
        let attributes = [
            "com.apple.metadata:_kMDItemUserTags": tags,
            "com.apple.quarantine": Data("0081;65000000;ZNotes;".utf8),
        ]
        for (name, value) in attributes {
            XCTAssertEqual(value.withUnsafeBytes { setxattr(file.path, name, $0.baseAddress, $0.count, 0, 0) }, 0)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = ["+a", "everyone allow readattr", file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(chmod(file.path, 0o640), 0)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: file.path)
        let before = try XCTUnwrap(FileFingerprint.of(file))
        let acl = try aclText()
        try AtomicFile.write(Data("replaced".utf8), to: file)
        let after = try XCTUnwrap(FileFingerprint.of(file))
        XCTAssertNotEqual(before.inode, after.inode)
        XCTAssertFalse(before.sameVersion(as: after))
        XCTAssertEqual(try aclText(), acl)
        XCTAssertEqual(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o640)
        for (name, value) in attributes {
            var bytes = Data(count: value.count)
            let count = bytes.withUnsafeMutableBytes { getxattr(file.path, name, $0.baseAddress, $0.count, 0, 0) }
            XCTAssertEqual(count, value.count)
            XCTAssertEqual(bytes, value)
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["note"])
    }

    private func aclText() throws -> String {
        let acl = try XCTUnwrap(acl_get_file(file.path, ACL_TYPE_EXTENDED))
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let text = try XCTUnwrap(acl_to_text(acl, nil))
        defer { acl_free(text) }
        return String(cString: text)
    }

    func testHardLinkAndShortWrite() throws {
        try fm.linkItem(at: file, to: link)
        let before = try XCTUnwrap(FileFingerprint.of(file))
        try AtomicFile.write(new, to: file)
        XCTAssertEqual(FileFingerprint.of(file)?.inode, before.inode)
        XCTAssertEqual(try Data(contentsOf: link), new)
        XCTAssertEqual(try Data(contentsOf: file), new)
    }

    func testLockedDirectory() throws {
        try XCTSkipIf(geteuid() == 0)
        XCTAssertEqual(chmod(dir.path, 0o500), 0)
        XCTAssertThrowsError(try AtomicFile.write(new, to: file, preservePermissions: false))
        XCTAssertEqual(chmod(file.path, 0o400), 0)
        XCTAssertThrowsError(try AtomicFile.write(new, to: file))
        XCTAssertEqual(try Data(contentsOf: file), old)
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        try AtomicFile.write(new, to: file)
        XCTAssertEqual(try Data(contentsOf: file), new)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["note"])
    }

    func testSessionReplacesHardLink() throws {
        try fm.linkItem(at: file, to: link)
        try AtomicFile.write(new, to: file, preservePermissions: false)
        XCTAssertEqual(try Data(contentsOf: link), old)
        XCTAssertEqual(try Data(contentsOf: file), new)
    }

    func testRollbackAfterPartialWrite() throws {
        XCTAssertThrowsError(
            try AtomicFile.writeInPlace(to: file, fullSync: false, backupDirectory: dir) { fd in
                XCTAssertEqual(ftruncate(fd, 100), 0)
                throw AtomicFileError.posix("write", ENOSPC)
            })
        XCTAssertEqual(try Data(contentsOf: file), old)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["note"])
    }

    func testFailedRestoreKeepsBackup() throws {
        XCTAssertThrowsError(
            try AtomicFile.writeInPlace(to: file, fullSync: false, backupDirectory: dir) { fd in
                XCTAssertEqual(ftruncate(fd, 0), 0)
                let readOnly = open(file.path, O_RDONLY)
                defer { close(readOnly) }
                XCTAssertEqual(dup2(readOnly, fd), fd)
                throw AtomicFileError.posix("write", EIO)
            }
        ) { error in
            let names = try? fm.contentsOfDirectory(atPath: dir.path)
            guard let name = names?.first(where: { $0.hasSuffix(".bak") }) else {
                return XCTFail("Missing recovery copy")
            }
            let backup = dir.appendingPathComponent(name)
            XCTAssertTrue(error.localizedDescription.contains(backup.path))
            XCTAssertEqual(try? Data(contentsOf: backup), old)
        }
    }

    func testSuccessfulOverwriteRemovesBackup() throws {
        try AtomicFile.writeInPlace(to: file, fullSync: false, backupDirectory: dir) { fd in
            XCTAssertEqual(ftruncate(fd, 0), 0)
        }
        XCTAssertEqual(try Data(contentsOf: file), Data())
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["note"])
    }

    func testTempNameTooLongDoesNotOverwrite() throws {
        let long = dir.appendingPathComponent(String(repeating: "a", count: 250))
        try fm.moveItem(at: file, to: long)
        XCTAssertThrowsError(try AtomicFile.write(new, to: long))
        XCTAssertEqual(try Data(contentsOf: long), old)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), [long.lastPathComponent])
    }

    func testBackupFailureLeavesOriginalUntouched() throws {
        XCTAssertThrowsError(
            try AtomicFile.writeInPlace(to: file, fullSync: false, backupDirectory: file) { _ in
                XCTFail("Overwrite started without a backup")
            })
        XCTAssertEqual(try Data(contentsOf: file), old)
    }
}
