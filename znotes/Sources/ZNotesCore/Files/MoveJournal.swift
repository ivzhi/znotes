import Darwin
import Foundation

/// A renaming, a move or a copy that is about to happen, with everything znotes needs to know after a crash in the
/// middle of it.
public struct MoveRecord: Codable, Equatable, Sendable {
    public let id: UUID
    public let from: String
    public let to: String
    let inode: UInt64
    let mayLeaveReservation: Bool
    /// Paths in the session and in the lists of znotes that lead through the file or folder.
    let followers: [Follower]
    /// Another folder: the name may be the same.
    let changesFolder: Bool?
    /// Another file has the new name until it goes to the Trash.
    let replaces: Bool?
    /// The file is written here first and then gets its name. Nil: it is only renamed.
    public let temporary: String?
    /// The old file stays.
    let isCopy: Bool?
    /// The version that was copied, and the version the copy has on its disk. Nil: the copy is not complete.
    private(set) var source: FileFingerprint?
    private(set) var copied: FileFingerprint?
    /// The name the copy got at the next launch, when its own was not free any more.
    private(set) var rescued: String?

    /// `temporary`: the way through a copy.
    public init(_ entry: RenamedEntry, followers: [Follower], temporary: String? = nil, isCopy: Bool = false, replaces: Bool = false) {
        id = UUID()
        (from, to, inode) = (entry.from, entry.to, entry.id.inode)
        mayLeaveReservation = entry.mayLeaveReservation
        self.followers = followers
        changesFolder = entry.changesFolder
        self.temporary = temporary
        self.isCopy = isCopy
        self.replaces = replaces
    }

    fileprivate mutating func complete(_ copy: FileCopy.Versions) { (source, copied) = (copy.source, copy.copy) }
}

/// `session/moves.json`: written before a file is renamed, moved or copied, removed after the session has the new path. A tab finds its
/// file at the next launch wherever znotes was killed in between.
///
/// One file at a time. After the launch it is used only on the queue that writes the session.
public final class MoveJournal: @unchecked Sendable {
    /// The session with the last renaming could not be written yet.
    public struct Unfinished: Error {}

    public let url: URL
    /// The record in the file.
    private var current: MoveRecord?

    public init(directory: URL) { url = directory.appendingPathComponent("moves.json") }

    /// `fullSync` off: only a crash of znotes may leave something behind, nothing is lost when the power goes.
    public func begin(_ record: MoveRecord, fullSync: Bool = true) throws {
        guard current == nil else { throw Unfinished() }
        try write(record, fullSync: fullSync)
    }

    /// The copy is on the disk as a whole, under its temporary name.
    public func copied(_ id: UUID, _ versions: FileCopy.Versions) throws {
        guard var record = current, record.id == id else { return }
        record.complete(versions)
        try write(record, fullSync: true)
    }

    private func write(_ record: MoveRecord, fullSync: Bool) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AtomicFile.write(JSONEncoder().encode(record), to: url, fullSync: fullSync, preservePermissions: false, followSymlinks: false)
        current = record
    }

    /// The new name must be on the disk before a session that relies on it.
    public func syncRenaming(_ id: UUID) {
        if let current, current.id == id { AtomicFile.syncDirectory(URL(fileURLWithPath: FilePath.parent(current.to))) }
    }

    /// The session has the new paths, or nothing was renamed.
    public func finish(_ id: UUID) {
        guard current?.id == id else { return }
        remove()
    }

    private func remove() {
        current = nil
        guard unlink(url.path) == 0 else { return }
        AtomicFile.syncDirectory(url.deletingLastPathComponent())
    }

    public struct Recovered: Sendable {
        public let id: UUID
        /// Old path → new path.
        public let paths: [String: String]
        /// Another disk may keep another date: the version of the tabs that had `old` is `new` now.
        public let versions: (old: FileFingerprint, new: FileFingerprint)?
    }

    /// At launch: the new paths, when the session may still have the old ones. Call `finish` once it is written.
    /// Nil: nothing was renamed, and there is nothing left of the attempt.
    public func recover() -> Recovered? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        current = try? JSONDecoder().decode(MoveRecord.self, from: data)
        guard var record = current else { remove(); return nil }
        if let temporary = record.temporary {
            // Written first: killed in between, the next launch must know where to look.
            if record.takeAnotherName(temporary) { try? write(record, fullSync: true) }
            guard record.finishCopy(temporary) else { remove(); return nil }
            let versions = record.source.flatMap { old in record.copied.map { (old: old, new: $0) } }
            return Recovered(id: record.id, paths: record.newPaths(of: record.followers), versions: versions)
        }
        guard record.happened else {
            if record.mayLeaveReservation { record.removeReservation() }
            remove()
            return nil
        }
        return Recovered(id: record.id, paths: record.newPaths(of: record.followers), versions: nil)
    }
}

extension MoveRecord {
    fileprivate func newPaths(of followers: [Follower]) -> [String: String] {
        guard let rescued else { return followers.newPaths() }
        // `to` is another file: they all go to the copy.
        return Dictionary(followers.map { ($0.path, rescued) }, uniquingKeysWith: { a, _ in a })
    }

    private func exists(_ path: String) -> Bool { RenamedEntry.id(path) != nil }

    /// A link has no version, and it is made in one step.
    private func isWhole(_ temporary: String) -> Bool {
        copied != nil || (try? FileManager.default.destinationOfSymbolicLink(atPath: temporary)) != nil
    }

    /// The power went while a file was being replaced: the old file is gone, and the replaced one is back at the new place.
    /// The only copy gets a free name next to it. True: the record has a new name.
    fileprivate mutating func takeAnotherName(_ temporary: String) -> Bool {
        guard isCopy != true, isWhole(temporary), exists(temporary), !exists(from) else { return false }
        if mayLeaveReservation, replaces != true { RenamedEntry.removeReservation(to) }
        guard exists(rescued ?? to) else { return false }
        let folder = FilePath.parent(to)
        rescued = FilePath.join(folder, FileCopy.freeName(for: FilePath.name(to), in: folder))
        return true
    }

    /// Only the case of letters changes: both paths may lead to the file, before and after.
    private var isCaseOnly: Bool { changesFolder != true && RenamedEntry.sameName(FilePath.name(from), FilePath.name(to)) }

    fileprivate var happened: Bool {
        guard let new = RenamedEntry.id(to) else { return false }
        if isCaseOnly {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: FilePath.parent(to))) ?? []
            return names.contains(FilePath.name(to)) && !names.contains(FilePath.name(from))
        }
        // The file may have been saved by another program since: then it has another number.
        guard let old = RenamedEntry.id(from) else { return true }
        return new.inode == inode && old.inode != inode
    }

    /// The way through a copy. True: the file is at its new place only. What is left of the attempt goes.
    fileprivate func finishCopy(_ temporary: String) -> Bool {
        let isMove = isCopy != true
        let isWhole = isWhole(temporary), place = rescued ?? to
        // The power went: the old file is gone, and the new one has not got its name on the disk.
        if isMove, isWhole, exists(temporary), !exists(from), !exists(place) { try? FileCopy.place(temporary, at: place) }
        if exists(temporary) {
            // Nobody has the text but the copy.
            guard !isMove || !isWhole || exists(from) else { return false }
            if mayLeaveReservation, replaces != true { RenamedEntry.removeReservation(to) }
            unlink(temporary)
            return false
        }
        return isMove && !exists(from) && exists(place)
    }

    fileprivate func removeReservation() {
        if !isCaseOnly, replaces != true, RenamedEntry.id(from) != nil { RenamedEntry.removeReservation(to) }
    }
}

extension Sequence where Element == Follower {
    /// Old path → new path, for those that have another one now.
    public func newPaths() -> [String: String] {
        var paths: [String: String] = [:]
        for follower in self { if let new = follower.newPath(), new != follower.path { paths[follower.path] = new } }
        return paths
    }
}

extension SessionState {
    /// Files and folders have other paths now.
    public mutating func follow(_ paths: [String: String]) {
        for w in windows.indices { windows[w].follow(paths) }
    }

    public mutating func follow(_ move: MoveJournal.Recovered) {
        if let versions = move.versions {
            for w in windows.indices {
                for t in windows[w].tabs.indices where windows[w].tabs[t].filePath.map({ move.paths[$0] != nil }) == true
                    && windows[w].tabs[t].fingerprint?.sameVersion(as: versions.old) == true { windows[w].tabs[t].fingerprint = versions.new }
            }
        }
        follow(move.paths)
    }
}

extension WindowState {
    public mutating func follow(_ paths: [String: String]) {
        for t in tabs.indices { if let new = tabs[t].filePath.flatMap({ paths[$0] }) { tabs[t].filePath = new } }
        tree?.follow(paths)
    }
}

extension TreeState {
    public mutating func follow(_ paths: [String: String]) { expanded = expanded.map { paths[$0] ?? $0 } }
}
