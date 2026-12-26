import Darwin
import Foundation

/// Why there is no copy. Nothing is left of it, and the file it was made of is as it was.
public enum CopyFailure: Error, Equatable, Sendable {
    case stopped
    /// Another program writes the file all the time.
    case changing
    /// A pipe or a device: reading it may never end.
    case notAFile
    case read(RenameFailure)
    case write(RenameFailure)
    case diskFull
    /// More than the disk allows for one file.
    case tooBig

    static func writing(_ code: Int32) -> CopyFailure {
        switch code {
        case ECANCELED: .stopped
        case ENOSPC, EDQUOT: .diskFull
        case EFBIG: .tooBig
        default: .write(RenameFailure(code))
        }
    }
}

/// How far the copying is, and the way to stop it from another thread.
public final class CopyControl: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var bytes: Int64 = 0
    /// For tests: called on the thread that copies.
    public var onProgress: () -> Void = {}

    public init() {}

    public var isStopped: Bool { lock.withLock { stopped } }
    public func stop() { lock.withLock { stopped = true } }
    /// Of the file being copied now.
    public var copiedBytes: Int64 { lock.withLock { bytes } }

    func copied(_ n: Int64) {
        lock.withLock { bytes = n }
        onProgress()
    }
}

/// A file is first written under a temporary name next to its new place and gets its name as a whole. Not on the main
/// thread, except `place`.
public enum FileCopy {
    /// The copied version and the version of the copy: some disks round the date.
    public struct Versions: Equatable, Sendable {
        public let source: FileFingerprint
        public let copy: FileFingerprint
    }

    /// Hidden, unique, and not longer than the disk allows, whatever the name of the file is.
    public static func temporaryPath(for path: String) -> String {
        FilePath.join(FilePath.parent(path), ".znotes-\(UUID().uuidString).tmp")
    }

    static let attempts = 3

    /// Copies the file, or a link itself, with its dates and attributes. Starts again when the file changes meanwhile.
    /// Nil: a link has no version. `fullSync`: the copy survives a power cut, the old file is about to go.
    public static func copy(_ from: String, to temporary: String, fullSync: Bool, control: CopyControl) throws(CopyFailure) -> Versions? {
        for _ in 0..<attempts {
            if control.isStopped { throw .stopped }
            var st = stat()
            guard lstat(from, &st) == 0 else { throw .read(RenameFailure(errno)) }
            if st.st_mode & S_IFMT == S_IFLNK {
                try copyLink(from, to: temporary)
                return nil
            }
            guard st.st_mode & S_IFMT == S_IFREG else { throw .notAFile }
            let before = FileFingerprint.of(URL(fileURLWithPath: from))
            var isComplete = false
            defer { if !isComplete { unlink(temporary) } }
            try copyContents(from, st, to: temporary, control)
            try sync(temporary, fullSync)
            guard let before, before == FileFingerprint.of(URL(fileURLWithPath: from)) else { continue }
            guard let copy = FileFingerprint.of(URL(fileURLWithPath: temporary)) else { throw .write(.gone) }
            isComplete = true
            return Versions(source: before, copy: copy)
        }
        throw .changing
    }

    private static func copyLink(_ from: String, to temporary: String) throws(CopyFailure) {
        let target: String
        do { target = try FileManager.default.destinationOfSymbolicLink(atPath: from) } catch { throw .read(RenameFailure(EIO)) }
        guard symlink(target, temporary) == 0 else { throw .writing(errno) }
    }

    private static func copyContents(_ from: String, _ st: stat, to temporary: String, _ control: CopyControl) throws(CopyFailure) {
        // Tells "cannot be read" from "cannot be written".
        let fd = open(from, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw .read(RenameFailure(errno)) }
        defer { close(fd) }
        guard let state = copyfile_state_alloc() else { throw .write(.failed(ENOMEM)) }
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { what, stage, state, _, _, context in
            guard let context else { return COPYFILE_CONTINUE }
            let control = Unmanaged<CopyControl>.fromOpaque(context).takeUnretainedValue()
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
                var n: off_t = 0
                if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &n) == 0 { control.copied(n) }
            }
            if stage == COPYFILE_ERR { return COPYFILE_QUIT }
            return control.isStopped ? COPYFILE_QUIT : COPYFILE_CONTINUE
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(control).toOpaque())
        // On the same disk that is no copying at all: both files share their contents until one of them is changed.
        let result = copyfile(from, temporary, state, copyfile_flags_t(COPYFILE_CLONE)), code = errno
        guard result == 0 else { throw control.isStopped ? .stopped : .writing(code) }
        // "Locked" goes to the copy too, and a locked file cannot get its name.
        if st.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 { lchflags(temporary, st.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND) & UInt32(UF_SETTABLE)) }
        let born = Date(timeIntervalSince1970: Double(st.st_birthtimespec.tv_sec) + Double(st.st_birthtimespec.tv_nsec) / 1e9)
        try? FileManager.default.setAttributes([.creationDate: born], ofItemAtPath: temporary) // not every disk has it
    }

    private static func sync(_ path: String, _ full: Bool) throws(CopyFailure) {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw .writing(errno) }
        defer { close(fd) }
        do { try AtomicFile.syncFile(fd, fullSync: full) } catch { throw .writing(EIO) }
    }

    /// Another text with the rights and attributes of the file: a copy of a file whose tab has unsaved changes.
    public static func write(_ data: Data, attributesOf from: String, to temporary: String) throws(CopyFailure) {
        var st = stat()
        guard stat(from, &st) == 0 else { throw .read(RenameFailure(errno)) }
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw .writing(errno) }
        var isComplete = false
        defer {
            close(fd)
            if !isComplete { unlink(temporary) }
        }
        do {
            try AtomicFile.overwrite(data, fd: fd)
            try AtomicFile.copyAttributes(from: URL(fileURLWithPath: from), to: URL(fileURLWithPath: temporary), fd)
            guard fchmod(fd, st.st_mode & 0o7777) == 0 else { throw AtomicFileError.posix("chmod", errno) }
            try AtomicFile.syncFile(fd, fullSync: false)
        } catch AtomicFileError.posix(_, let code) { throw .writing(code) } catch { throw .writing(EIO) }
        isComplete = true
    }

    /// The copy gets its name. Never replaces a file.
    public static func place(_ temporary: String, at path: String, reserved: () -> Void = {}) throws(RenameFailure) {
        guard let entry = RenamedEntry(temporary, to: path) else { throw .gone }
        try entry.rename(reserved: reserved)
    }

    /// `a.txt` → `a 2.txt`, `a 3.txt`: the first name nobody has. `word`: `a copy.txt`, `a copy 2.txt`.
    public static func freeName(for name: String, in folder: String, word: ((String) -> String)? = nil) -> String {
        let whole = name as NSString, ext = whole.pathExtension
        let stem = word?(whole.deletingPathExtension) ?? whole.deletingPathExtension
        for n in 1... {
            if n == 1, word == nil { continue }
            let free = stem + (n == 1 ? "" : " \(n)") + (ext.isEmpty ? "" : "." + ext)
            if RenamedEntry.id(FilePath.join(folder, free)) == nil { return free }
        }
        return name // never reached
    }

    /// Something is at the path: a file, a folder, or a link that leads nowhere.
    public static func isTaken(_ path: String) -> Bool { RenamedEntry.id(path) != nil }

    public static func isSameFolder(_ a: String, _ b: String) -> Bool {
        guard let id = RenamedEntry.id(a, followingLinks: true) else { return false }
        return id == RenamedEntry.id(b, followingLinks: true)
    }

    /// Network disks have no Trash. Other disks without it are found out only by trying.
    public static func mayHaveTrash(_ path: String) -> Bool {
        var fs = statfs()
        return statfs(path, &fs) != 0 || fs.f_flags & UInt32(MNT_LOCAL) != 0
    }
}
