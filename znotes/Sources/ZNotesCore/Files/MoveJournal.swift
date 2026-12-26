import Darwin
import Foundation

/// A renaming that is about to happen, with everything znotes needs to know after a crash in the middle of it.
public struct MoveRecord: Codable, Equatable, Sendable {
    public let id: UUID
    public let from: String
    public let to: String
    let inode: UInt64
    let mayLeaveReservation: Bool
    /// Paths in the session and in the lists of znotes that lead through the file or folder.
    let followers: [Follower]

    public init(_ entry: RenamedEntry, followers: [Follower]) {
        id = UUID()
        (from, to, inode) = (entry.from, entry.to, entry.id.inode)
        mayLeaveReservation = entry.mayLeaveReservation
        self.followers = followers
    }
}

/// `session/moves.json`: written before a file is renamed, removed after the session has the new path. A tab finds its
/// file at the next launch wherever znotes was killed in between.
///
/// One renaming at a time. After the launch it is used only on the queue that writes the session.
public final class MoveJournal: @unchecked Sendable {
    /// The session with the last renaming could not be written yet.
    public struct Unfinished: Error {}

    public let url: URL
    /// The record in the file.
    private var current: MoveRecord?

    public init(directory: URL) { url = directory.appendingPathComponent("moves.json") }

    public func begin(_ record: MoveRecord) throws {
        guard current == nil else { throw Unfinished() }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AtomicFile.write(JSONEncoder().encode(record), to: url, preservePermissions: false, followSymlinks: false)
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

    /// At launch: old path → new path, when the session may still have the old ones. Call `finish` once it is written.
    /// Nil: nothing was renamed, and there is nothing left of the attempt.
    public func recover() -> (id: UUID, paths: [String: String])? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        current = try? JSONDecoder().decode(MoveRecord.self, from: data)
        guard let record = current else { remove(); return nil }
        guard record.happened else {
            if record.mayLeaveReservation { record.removeReservation() }
            remove()
            return nil
        }
        return (record.id, record.newPaths(of: record.followers))
    }
}

extension MoveRecord {
    fileprivate func newPaths(of followers: [Follower]) -> [String: String] { followers.newPaths() }

    /// Only the case of letters changes: both paths may lead to the file, before and after.
    private var isCaseOnly: Bool { RenamedEntry.sameName(FilePath.name(from), FilePath.name(to)) }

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

    fileprivate func removeReservation() {
        if !isCaseOnly, RenamedEntry.id(from) != nil { RenamedEntry.removeReservation(to) }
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
