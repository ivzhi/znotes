import Darwin
import Foundation

/// One name in a folder. Kind, dates and size of a link are those of what it points to.
public struct FileEntry: Equatable, Sendable {
    /// `other`: a pipe, a socket, a device or a link that leads nowhere.
    public enum Kind: Sendable { case folder, file, other }

    public var name: String
    public var kind: Kind
    /// Where a symbolic link points to, as it is written in the link; nil: not a link.
    public var linkTarget: String?
    /// The real path of what the link points to; nil: not a link, or it leads nowhere.
    public var linkedPath: String?
    public var isHidden: Bool
    /// Seconds since 1970; nil when unknown.
    public var created: Double?
    public var modified: Double?
    public var size: Int64

    public init(name: String, kind: Kind, linkTarget: String? = nil, linkedPath: String? = nil, isHidden: Bool = false,
                created: Double? = nil, modified: Double? = nil, size: Int64 = 0) {
        self.name = name
        self.kind = kind
        self.linkTarget = linkTarget
        self.linkedPath = linkedPath
        self.isHidden = isHidden
        self.created = created
        self.modified = modified
        self.size = size
    }

    public var isLink: Bool { linkTarget != nil }

    /// What the columns of the tree show and what files are sorted by.
    public var stat: FileStat {
        get { FileStat(created: created, modified: modified, size: size) }
        set { (created, modified, size) = (newValue.created, newValue.modified, newValue.size) }
    }

    /// Everything the tree shows without the columns of dates and size.
    func looksLike(_ other: FileEntry) -> Bool {
        name == other.name && kind == other.kind && linkTarget == other.linkTarget && linkedPath == other.linkedPath && isHidden == other.isHidden
    }
}

public struct FileStat: Equatable, Sendable {
    public var created: Double?
    public var modified: Double?
    public var size: Int64

    public init(created: Double?, modified: Double?, size: Int64) {
        self.created = created
        self.modified = modified
        self.size = size
    }
}

/// What is in a folder, sorted by name. Reading may take long, or forever on a disk that does not answer: never on the
/// main thread.
public struct DirectoryListing: Sendable {
    public enum Failure: Equatable, Sendable {
        case noAccess
        case missing
        /// errno of the system call.
        case failed(Int32)
    }

    /// As asked for; `realPath` has no links in it.
    public let path: String
    public let realPath: String
    public private(set) var folders: [FileEntry]
    /// Files and `other`.
    public private(set) var files: [FileEntry]
    public let failure: Failure?

    public init(path: String, realPath: String? = nil, entries: [FileEntry] = [], failure: Failure? = nil) {
        self.path = path
        self.realPath = realPath ?? path
        self.failure = failure
        let sorted = entries.sorted(by: Self.byName)
        folders = sorted.filter { $0.kind == .folder }
        files = sorted.filter { $0.kind != .folder }
    }

    /// As in Finder: `file2` before `file10`, the case does not matter.
    static func byName(_ a: FileEntry, _ b: FileEntry) -> Bool {
        switch a.name.localizedStandardCompare(b.name) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a.name < b.name
        }
    }

    /// `stats`: dates and sizes are on the screen or in the order.
    func looksLike(_ other: DirectoryListing, stats: Bool) -> Bool {
        func same(_ a: FileEntry, _ b: FileEntry) -> Bool { a.looksLike(b) && (!stats || a.stat == b.stat) }
        return failure == other.failure && realPath == other.realPath
            && folders.elementsEqual(other.folders, by: same) && files.elementsEqual(other.files, by: same)
    }

    /// The same folder at another place.
    func moved(to path: String, realPath: String) -> DirectoryListing {
        DirectoryListing(path: path, realPath: realPath, entries: folders + files, failure: failure)
    }

    /// One entry has another name.
    func renaming(_ old: String, to new: String) -> DirectoryListing {
        let entries = (folders + files).filter { $0.name != new || new == old }.map { entry in
            guard entry.name == old else { return entry }
            var e = entry
            e.name = new
            // Hidden by its name, or by a flag that stays.
            e.isHidden = new.hasPrefix(".") || entry.isHidden && !old.hasPrefix(".")
            return e
        }
        return DirectoryListing(path: path, realPath: realPath, entries: entries, failure: failure)
    }

    /// New dates and sizes by names; the names stay.
    mutating func update(_ stats: [String: FileStat]) {
        for i in folders.indices { if let new = stats[folders[i].name] { folders[i].stat = new } }
        for i in files.indices { if let new = stats[files[i].name] { files[i].stat = new } }
    }

    /// Asks the disk again about these entries of `folder`: those with another date or size now. A folder is not told
    /// that a file inside it has grown. Asks the disk: never on the main thread.
    public static func changedStats(of entries: [FileEntry], in folder: String) -> [String: FileStat] {
        guard let dir = opendir(folder) else { return [:] }
        defer { closedir(dir) }
        let real = FilePath.real(folder) ?? folder
        let mounts = Mounts()
        var changed: [String: FileStat] = [:]
        for old in entries {
            let new = entry(old.name, type: Int32(DT_UNKNOWN), in: dir, realFolder: real, mounts)
            // Without an answer the entry has no date: the old one is better than nothing.
            if new.modified != nil, new.stat != old.stat { changed[old.name] = new.stat }
        }
        return changed
    }

    /// Reads the folder itself, nothing inside its folders.
    public static func read(_ path: String) -> DirectoryListing {
        guard let dir = opendir(path) else { return DirectoryListing(path: path, failure: failure(errno)) }
        defer { closedir(dir) }
        let real = FilePath.real(path) ?? path
        let mounts = Mounts()
        var entries: [FileEntry] = []
        while true {
            errno = 0
            guard let record = readdir(dir) else { break }
            // The record is shorter than `dirent`: only its own bytes are read.
            let raw = UnsafeRawPointer(record)
            let length = Int(raw.load(fromByteOffset: MemoryLayout<dirent>.offset(of: \.d_namlen)!, as: UInt16.self))
            let type = raw.load(fromByteOffset: MemoryLayout<dirent>.offset(of: \.d_type)!, as: UInt8.self)
            let bytes = UnsafeRawBufferPointer(start: raw + MemoryLayout<dirent>.offset(of: \.d_name)!, count: length)
            let name = String(decoding: bytes, as: UTF8.self)
            if name.isEmpty || name == "." || name == ".." { continue }
            entries.append(entry(name, type: Int32(type), in: dir, realFolder: real, mounts))
        }
        let code = errno
        return DirectoryListing(path: path, realPath: real, entries: entries, failure: entries.isEmpty && code != 0 ? failure(code) : nil)
    }

    private static func failure(_ code: Int32) -> Failure {
        switch code {
        case EACCES, EPERM: .noAccess
        case ENOENT, ENOTDIR: .missing
        default: .failed(code)
        }
    }

    private static func entry(_ name: String, type: Int32, in dir: UnsafeMutablePointer<DIR>, realFolder: String, _ mounts: Mounts) -> FileEntry {
        var e = FileEntry(name: name, kind: .other, isHidden: name.hasPrefix("."))
        let path = FilePath.join(realFolder, name)
        // A question about the folder a disk is mounted on goes to the disk, which may not answer: its neighbors must not wait.
        if type == Int32(DT_DIR), mounts.points.contains(path) {
            e.kind = .folder
            return e
        }
        var st = stat()
        guard fstatat(dirfd(dir), name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            e.kind = kind(directoryType: type)
            return e
        }
        if st.st_flags & UInt32(UF_HIDDEN) != 0 { e.isHidden = true }
        if st.st_mode & S_IFMT == S_IFLNK {
            let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? ""
            e.linkTarget = target
            let full = target.hasPrefix("/") ? target : FilePath.join(realFolder, target)
            guard let (linked, real) = mounts.isRemote(full) ? withTimeout({ follow(path) }) : follow(path) else { return e }
            st = linked
            e.linkedPath = real
        }
        e.kind = kind(mode: st.st_mode)
        e.created = seconds(st.st_birthtimespec)
        e.modified = seconds(st.st_mtimespec)
        e.size = Int64(st.st_size)
        return e
    }

    private static func follow(_ path: String) -> (stat, String)? {
        var st = stat()
        guard stat(path, &st) == 0, let real = FilePath.real(path) else { return nil }
        return (st, real)
    }

    private final class Answer<T>: @unchecked Sendable { var value: T? }

    /// Nil when the disk does not answer for a second. The thread that asked stays with it.
    private static func withTimeout<T>(_ ask: @escaping () -> T?) -> T? {
        let answer = Answer<T>(), done = DispatchSemaphore(value: 0)
        let thread = Thread {
            answer.value = ask()
            done.signal()
        }
        thread.start()
        return done.wait(timeout: .now() + 1) == .success ? answer.value : nil
    }

    private static func kind(mode: mode_t) -> FileEntry.Kind {
        switch mode & S_IFMT {
        case S_IFDIR: .folder
        case S_IFREG: .file
        default: .other
        }
    }

    private static func kind(directoryType: Int32) -> FileEntry.Kind {
        switch directoryType {
        case Int32(DT_DIR): .folder
        case Int32(DT_REG): .file
        default: .other
        }
    }

    private static func seconds(_ t: timespec) -> Double { Double(t.tv_sec) + Double(t.tv_nsec) / 1e9 }

    /// Mounted disks, from the memory of the kernel: no disk is asked.
    private struct Mounts {
        var points = Set<String>()
        private var remote: [String] = []

        init() {
            let count = getfsstat(nil, 0, MNT_NOWAIT)
            guard count > 0 else { return }
            var list: [statfs] = Array(repeating: statfs(), count: Int(count) + 4)
            let got = getfsstat(&list, Int32(list.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
            for var fs in list.prefix(Int(max(0, got))) {
                let point = withUnsafeBytes(of: &fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                points.insert(point)
                if fs.f_flags & UInt32(MNT_LOCAL) == 0 { remote.append(point) }
            }
        }

        func isRemote(_ path: String) -> Bool { remote.contains { FilePath.isInside(path, $0) || path == $0 } }
    }
}

/// Paths as strings: absolute, without a slash at the end, `/` for the root.
public enum FilePath {
    public static let root = "/"

    public static func join(_ folder: String, _ name: String) -> String { folder == root ? root + name : folder + "/" + name }

    // By bytes, as the disk sees a path. By characters Swift takes seconds to get back through a long name (quadratic in a
    // row of flags), and a slash with a combining mark after it is not found.
    public static func parent(_ path: String) -> String {
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")), slash != path.startIndex else { return root }
        return String(path[..<slash])
    }

    public static func name(_ path: String) -> String {
        path.utf8.lastIndex(of: UInt8(ascii: "/")).map { String(path[path.utf8.index(after: $0)...]) } ?? path
    }

    /// Is the path somewhere inside the folder?
    public static func isInside(_ path: String, _ folder: String) -> Bool {
        folder == root ? path != root && path.hasPrefix(root) : path.hasPrefix(folder + "/")
    }

    /// The path without symbolic links, as the disk spells it; nil when there is nothing at the path. Asks the disk.
    public static func real(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }
}
