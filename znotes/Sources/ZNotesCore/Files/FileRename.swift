import Darwin
import Foundation

/// Why a file or a folder did not get its new name. Nothing has changed on the disk then.
public enum RenameFailure: Error, Equatable, Sendable {
    case taken
    /// There is nothing at the old path any more.
    case gone
    case noAccess
    case readOnly
    case nameTooLong
    /// The disk does not take such a name.
    case badName
    /// errno of the system call.
    case failed(Int32)

    init(_ code: Int32) {
        self = switch code {
        case EEXIST, ENOTEMPTY: .taken
        case ENOENT, ENOTDIR: .gone
        case EACCES, EPERM: .noAccess
        case EROFS: .readOnly
        case ENAMETOOLONG: .nameTooLong
        case EILSEQ, EINVAL: .badName
        default: .failed(code)
        }
    }
}

/// The file or folder being renamed or moved: the entry in its folder, not what a link points to.
public struct RenamedEntry: Equatable, Sendable {
    struct ID: Equatable, Sendable {
        let device: Int32
        let inode: UInt64
    }

    public let from: String
    public let to: String
    let id: ID
    private let parent: ID
    /// A link to a folder is one too: it looks like a folder in the tree.
    public let isFolder: Bool
    /// Not only another name. Two paths may lead to one folder.
    public let changesFolder: Bool
    /// Renaming is enough; otherwise the file has to be copied.
    public let staysOnDisk: Bool

    /// Nil: there is nothing at the path.
    public init?(_ path: String, newName: String) { self.init(path, to: FilePath.join(FilePath.parent(path), newName)) }

    /// The entry gets another place. Nil: there is nothing at the path.
    public init?(_ path: String, to newPath: String) {
        guard let id = Self.id(path), let parent = Self.id(FilePath.parent(path), followingLinks: true) else { return nil }
        from = path
        to = newPath
        self.id = id
        self.parent = parent
        var st = stat()
        isFolder = stat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR
        let folder = Self.id(FilePath.parent(newPath), followingLinks: true)
        changesFolder = folder != parent
        staysOnDisk = folder.map { $0.device == id.device } ?? true
    }

    /// The same file, not one that has been put at its place since.
    public func isSame(as other: RenamedEntry) -> Bool { id == other.id && parent == other.parent && from == other.from }

    static func id(_ path: String, followingLinks: Bool = false) -> ID? {
        var st = stat()
        guard (followingLinks ? stat(path, &st) : lstat(path, &st)) == 0 else { return nil }
        return ID(device: st.st_dev, inode: UInt64(st.st_ino))
    }

    /// `folder` has no links in it. The name is compared too: a file may have several, and on some disks all empty files
    /// have one number.
    fileprivate func isEntry(_ name: String, in folder: String) -> Bool {
        Self.sameName(name, FilePath.name(from)) && Self.id(FilePath.join(folder, name)) == id && Self.id(folder) == parent
    }

    static func sameName(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }

    // MARK: Renaming

    /// Another file has the new name.
    public var isTaken: Bool { Self.id(to) != nil && !isAnotherSpelling }

    /// The new name leads to the same entry: only the case differs, and the disk does not care about it.
    private var isAnotherSpelling: Bool {
        guard !changesFolder, Self.sameName(FilePath.name(from), FilePath.name(to)), Self.id(to) == id else { return false }
        // A second name of the same file on a disk that does care.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: FilePath.parent(from))) ?? [FilePath.name(to)]
        return !names.contains(FilePath.name(to))
    }

    /// Never replaces a file. `reserved`: the new name is taken by an empty file for a moment, on a disk that cannot
    /// rename without replacing (exFAT).
    public func rename(reserved: () -> Void = {}) throws(RenameFailure) {
        if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        switch code {
        case EEXIST:
            guard isAnotherSpelling else { throw .taken }
            try replace()
        case ENOTSUP, EINVAL: try renameReserving(reserved: reserved)
        default: throw RenameFailure(code)
        }
    }

    /// For disks without `RENAME_EXCL`: the name is taken first, which fails when somebody has it, and then replaced.
    func renameReserving(reserved: () -> Void = {}) throws(RenameFailure) {
        if isAnotherSpelling { return try replace() }
        var st = stat()
        guard lstat(from, &st) == 0 else { throw RenameFailure(errno) }
        // A folder can only replace a folder.
        if st.st_mode & S_IFMT == S_IFDIR {
            guard mkdir(to, 0o700) == 0 else { throw RenameFailure(errno) }
        } else {
            let fd = open(to, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw RenameFailure(errno) }
            close(fd)
        }
        reserved()
        do { try replace() } catch {
            Self.removeReservation(to)
            throw error
        }
    }

    private func replace() throws(RenameFailure) {
        guard Darwin.rename(from, to) == 0 else { throw RenameFailure(errno) }
    }

    /// Only an empty file or folder goes.
    static func removeReservation(_ path: String) {
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        if st.st_mode & S_IFMT == S_IFDIR { rmdir(path) } else if st.st_mode & S_IFMT == S_IFREG, st.st_size == 0 { unlink(path) }
    }

    /// The disk may need a reservation, which stays there after a crash.
    var mayLeaveReservation: Bool {
        let folder = URL(fileURLWithPath: FilePath.parent(to), isDirectory: true)
        return (try? folder.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey]))?.volumeSupportsExclusiveRenaming != true
    }
}

/// A path that goes through the entry being renamed, and where it will lead afterwards. Made before the entry is renamed,
/// asked after it. Paths are followed on the disk, not compared: `/tmp` is `/private/tmp`, and `A.txt` may be `a.txt`.
public struct Follower: Codable, Equatable, Sendable {
    public let path: String
    /// The path with the new name in it; nil: only a link in the path leads to the entry.
    private let renamed: String?
    /// The new path without any links.
    private let real: String?

    /// Nil: the path has nothing to do with the entry.
    public init?(_ path: String, _ entry: RenamedEntry) {
        let parts = path.split(separator: "/").map(String.init), newName = FilePath.name(entry.to)
        /// `index`: which part of `path` it is; nil: of a link.
        var ahead: [(name: String, index: Int?)] = parts.enumerated().reversed().map { ($0.element, $0.offset) }
        var folder: [String] = [], links = 0
        /// Where the entry is in `folder`.
        var place: Int?
        var renamed: String?, isThrough = false
        while let (name, index) = ahead.popLast() {
            if name == "." { continue }
            if name == ".." {
                _ = folder.popLast()
                if let p = place, p >= folder.count { place = nil }
                continue
            }
            let parent = "/" + folder.joined(separator: "/"), isEntry = entry.isEntry(name, in: parent)
            if isEntry {
                isThrough = true
                if let index, renamed == nil {
                    let rest = parts[(index + 1)...]
                    renamed = entry.changesFolder ? ([entry.to] + rest).joined(separator: "/") : "/" + (parts[..<index] + [newName] + rest).joined(separator: "/")
                }
            }
            if let target = Self.link(FilePath.join(parent, name)) {
                links += 1
                guard links <= 32 else { break }
                if target.hasPrefix("/") { (folder, place) = ([], nil) }
                ahead += target.split(separator: "/").reversed().map { (String($0), nil) }
            } else {
                if isEntry { place = folder.count }
                folder.append(name)
            }
        }
        guard isThrough else { return nil }
        if let place {
            folder[place] = newName
            if entry.changesFolder, let new = FilePath.real(FilePath.parent(entry.to)) {
                folder.replaceSubrange(..<place, with: new.split(separator: "/").map(String.init))
            }
        }
        self.path = path
        self.renamed = renamed
        real = links > 32 ? nil : "/" + folder.joined(separator: "/")
    }

    /// Cheap, for paths that may be on a disk that does not answer: only a path with the name in it asks the disk.
    public static func ofPathWithName(_ path: String, _ entry: RenamedEntry) -> Follower? {
        let name = FilePath.name(entry.from)
        return path.split(separator: "/").contains { RenamedEntry.sameName(String($0), name) } ? Follower(path, entry) : nil
    }

    /// After the entry was renamed. Nil: the path still leads there.
    public func newPath() -> String? {
        if let renamed, Self.exists(renamed) { return renamed }
        if Self.exists(path) { return nil }
        // The way of the app to write paths: `/tmp`, not `/private/tmp`.
        if let real, Self.exists(real) { return URL(fileURLWithPath: real).standardizedFileURL.path }
        return renamed
    }

    private static func exists(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0
    }

    private static func link(_ path: String) -> String? {
        // An explicit pointer: `&` of a `[UInt8]` for a `char *` makes Swift 6.1 write over the variable, not into the array.
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(PATH_MAX)) { buffer in
            let n = readlink(path, buffer.baseAddress!, buffer.count)
            return n < 0 ? nil : String(decoding: UnsafeRawBufferPointer(buffer)[..<n], as: UTF8.self)
        }
    }
}

extension FilePath {
    /// The path after `old` became `new`: its own and those inside it.
    public static func moved(_ path: String, from old: String, to new: String) -> String {
        path == old ? new : isInside(path, old) ? new + path.dropFirst(old.count) : path
    }
}
