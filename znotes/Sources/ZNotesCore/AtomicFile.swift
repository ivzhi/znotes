import Foundation

public enum AtomicFileError: Error, LocalizedError {
    /// The system call that failed (with its path) and its errno: shown as it is in every language.
    case posix(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .posix(let op, let code): return "\(op): \(String(cString: strerror(code)))"
        }
    }
}

/// Normally replaces files atomically. Hard links and directory permission failures
/// require a non-atomic overwrite with a recovery copy for user files.
public enum AtomicFile {
    /// - Parameters:
    ///   - fullSync: use `F_FULLFSYNC` so the data reaches the physical medium (survives power loss).
    ///   - preservePermissions: retain user file permissions, ACLs, extended attributes and hard links.
    ///   - followSymlinks: if `url` is a symbolic link (or a chain of them), write to the file it points to and keep
    ///     the link itself intact. Without this, `rename` would replace the link with a regular file and leave the
    ///     real file unchanged.
    public static func write(
        _ data: Data, to target: URL, fullSync: Bool = true, preservePermissions: Bool = true,
        followSymlinks: Bool = true
    ) throws {
        let url = followSymlinks ? try resolveSymlinks(target) : target
        let dir = url.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        var st = stat()
        let existing = preservePermissions && lstat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
        if existing && st.st_nlink > 1 {
            return try writeInPlace(to: url, fullSync: fullSync) { try overwrite(data, fd: $0) }
        }

        let mode: mode_t = existing ? st.st_mode & 0o7777 : 0o644
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let code = errno
            if existing && (code == EACCES || code == EPERM) {
                return try writeInPlace(to: url, fullSync: fullSync) { try overwrite(data, fd: $0) }
            }
            throw AtomicFileError.posix("open \(tmp.path)", code)
        }
        var renamed = false
        defer {
            close(fd)
            if !renamed { unlink(tmp.path) }
        }
        try overwrite(data, fd: fd)
        if existing {
            try copyAttributes(from: url, to: tmp, fd)
        }
        guard fchmod(fd, mode) == 0 else { throw AtomicFileError.posix("chmod", errno) }
        try syncFile(fd, fullSync: fullSync)
        guard rename(tmp.path, url.path) == 0 else { throw AtomicFileError.posix("rename", errno) }
        renamed = true
        syncDirectory(dir)
    }

    /// Extended attributes and the access list; `fd`: the open `tmp`.
    static func copyAttributes(from url: URL, to tmp: URL, _ fd: Int32) throws {
        // Copy independently so unsupported ACLs don't suppress extended attributes.
        for flag in [COPYFILE_XATTR, COPYFILE_ACL] {
            if copyfile(url.path, tmp.path, nil, copyfile_flags_t(flag)) != 0 && errno != ENOTSUP {
                throw AtomicFileError.posix("copyfile", errno)
            }
        }
        try preserveQuarantine(from: url, to: fd)
    }

    // copyfile can rewrite the quarantine flags, timestamp and originating agent.
    private static func preserveQuarantine(from url: URL, to fd: Int32) throws {
        let name = "com.apple.quarantine"
        let size = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 0 else {
            if errno == ENOATTR || errno == ENOTSUP { return }
            throw AtomicFileError.posix("getxattr", errno)
        }
        var bytes = [UInt8](repeating: 0, count: max(size, 1))
        let count = getxattr(url.path, name, &bytes, bytes.count, 0, XATTR_NOFOLLOW)
        guard count >= 0 else { throw AtomicFileError.posix("getxattr", errno) }
        if fsetxattr(fd, name, bytes, count, 0, 0) != 0 && errno != ENOTSUP {
            throw AtomicFileError.posix("fsetxattr", errno)
        }
    }

    static func writeInPlace(
        to url: URL, fullSync: Bool, backupDirectory: URL = FileManager.default.temporaryDirectory,
        writeContents: (Int32) throws -> Void
    ) throws {
        let fd = open(url.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw AtomicFileError.posix("open \(url.path)", errno) }
        defer { close(fd) }
        let backup = backupDirectory.appendingPathComponent("znotes-\(UUID().uuidString).bak")
        let copy = open(backup.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard copy >= 0 else { throw AtomicFileError.posix("open \(backup.path)", errno) }
        var keepBackup = false
        defer {
            close(copy)
            if !keepBackup { unlink(backup.path) }
        }
        let flags = copyfile_flags_t(COPYFILE_DATA)
        guard fcopyfile(fd, copy, nil, flags) == 0 else { throw AtomicFileError.posix("fcopyfile", errno) }
        try syncFile(copy, fullSync: fullSync)
        do {
            try writeContents(fd)
            try syncFile(fd, fullSync: fullSync)
        } catch {
            do {
                guard lseek(copy, 0, SEEK_SET) == 0, lseek(fd, 0, SEEK_SET) == 0,
                    fcopyfile(copy, fd, nil, flags) == 0
                else { throw AtomicFileError.posix("restore", errno) }
                try syncFile(fd, fullSync: fullSync)
            } catch {
                keepBackup = true
                throw NSError(
                    domain: "AtomicFile", code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey: L("Не удалось восстановить файл. Прежнее содержимое сохранено в \(backup.path)",
                                                     "Restore failed. Original saved at \(backup.path)"),
                        NSUnderlyingErrorKey: error,
                    ])
            }
            throw error
        }
    }

    static func overwrite(_ data: Data, fd: Int32) throws {
        try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buf.count {
                let n = pwrite(fd, buf.baseAddress!.advanced(by: offset), buf.count - offset, off_t(offset))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw AtomicFileError.posix("write", n == 0 ? EIO : errno) }
                offset += n
            }
        }
        guard ftruncate(fd, off_t(data.count)) == 0 else { throw AtomicFileError.posix("truncate", errno) }
    }

    static func syncFile(_ fd: Int32, fullSync: Bool) throws {
        if fullSync && fcntl(fd, F_FULLFSYNC) == 0 { return }
        guard fsync(fd) == 0 else { throw AtomicFileError.posix("fsync", errno) }
    }

    /// Follows a chain of symbolic links from `url` to the final non-link path. Unlike `realpath`, the final target
    /// does not have to exist (a dangling link is saved by creating its target). Relative link targets are resolved
    /// against the link's directory.
    public static func resolveSymlinks(_ url: URL) throws -> URL {
        var path = url.path
        for _ in 0..<32 {
            var st = stat()
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK else { return URL(fileURLWithPath: path) }
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let n = readlink(path, &buf, Int(PATH_MAX))
            guard n >= 0 else { throw AtomicFileError.posix("readlink \(path)", errno) }
            let dest = String(decoding: buf[0..<n].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            path =
                dest.hasPrefix("/")
                ? dest
                : (URL(fileURLWithPath: path).deletingLastPathComponent().path as NSString).appendingPathComponent(dest)
        }
        throw AtomicFileError.posix("resolve \(url.path)", ELOOP)
    }

    public static func syncDirectory(_ dir: URL) {
        let dfd = open(dir.path, O_RDONLY | O_CLOEXEC)
        if dfd >= 0 {
            fsync(dfd)
            close(dfd)
        }
    }
}

/// Identity of a file version on disk, used to detect external modification.
public struct FileFingerprint: Codable, Equatable, Sendable {
    public var size: UInt64
    public var modified: Double
    public var inode: UInt64

    public init(size: UInt64, modified: Double, inode: UInt64) {
        self.size = size
        self.modified = modified
        self.inode = inode
    }

    public static func of(_ url: URL) -> FileFingerprint? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
        return FileFingerprint(size: UInt64(st.st_size), modified: mtime, inode: UInt64(st.st_ino))
    }

    /// Same contents version (inode may legitimately change on atomic saves, so it is not compared).
    public func sameVersion(as other: FileFingerprint) -> Bool {
        size == other.size && abs(modified - other.modified) < 0.000_001
    }
}
