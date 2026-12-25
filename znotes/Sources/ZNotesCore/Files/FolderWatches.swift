import Foundation

/// The watched folders of all windows. Every one takes a file descriptor, and a program started by Finder has only 256 of
/// them: when they run out, no file can be saved. So there is one limit for the whole app, and a folder shown in two
/// windows is watched once. Used on the main thread.
public final class FolderWatches: @unchecked Sendable {
    public static let shared = FolderWatches()
    /// The last expanded folders. The others are read again by `FolderMonitor.refresh`.
    public static let limit = 64

    private struct Client {
        weak var monitor: FolderMonitor?
        var folders: Set<String>
    }
    private var clients: [ObjectIdentifier: Client] = [:]
    /// Shown folder → when it was expanded, in any window: the bigger, the later.
    private var expanded: [String: Int] = [:]
    private var count = 0
    private var wanted = Set<String>()
    private var watches: [String: FolderWatch] = [:]
    /// Being opened in the background: a disk may take its time.
    private var opening = Set<String>()

    public init() {}

    deinit { watches.values.forEach { $0.cancel() } }

    public var paths: Set<String> { Set(watches.keys) }

    /// The folders one window shows, the last expanded one at the end.
    func show(_ folders: [String], for monitor: FolderMonitor) {
        let id = ObjectIdentifier(monitor), all = Set(folders), before = clients[id]?.folders ?? []
        guard all != before else { return }
        for path in folders where !before.contains(path) {
            count += 1
            expanded[path] = count
        }
        clients[id] = Client(monitor: monitor, folders: all)
        update(besides: id)
    }

    func remove(_ id: ObjectIdentifier) {
        if clients.removeValue(forKey: id) != nil { update(besides: id) }
    }

    private func update(besides id: ObjectIdentifier) {
        let shown = clients.values.reduce(into: Set<String>()) { $0.formUnion($1.folders) }
        expanded = expanded.filter { shown.contains($0.key) }
        let before = wanted
        wanted = expanded.count <= Self.limit ? shown : Set(expanded.sorted { $0.value > $1.value }.prefix(Self.limit).map(\.key))
        for path in before.subtracting(wanted) { watches.removeValue(forKey: path)?.cancel() }
        // A place got free for a folder of another window.
        if !wanted.isSubset(of: before) { monitors(besides: id).forEach { $0.watchMissing() } }
    }

    private func monitors(besides id: ObjectIdentifier? = nil, showing path: String? = nil) -> [FolderMonitor] {
        clients.filter { $0.key != id && (path == nil || $0.value.folders.contains(path!)) }.compactMap(\.value.monitor)
    }

    func isMissing(_ path: String) -> Bool { wanted.contains(path) && watches[path] == nil && !opening.contains(path) }

    /// True: the caller opens the watch and gives it to `opened`.
    func startOpening(_ path: String) -> Bool {
        guard wanted.contains(path), watches[path]?.isAlive != true else { return false }
        return opening.insert(path).inserted
    }

    /// `id`: the window that opened it and reads the folder itself.
    func opened(_ watch: FolderWatch?, _ path: String, by id: ObjectIdentifier) {
        opening.remove(path)
        guard let watch else { return }
        guard wanted.contains(path) else { return watch.cancel() }
        watches.updateValue(watch, forKey: path)?.cancel()
        // The other windows may have read the folder before it was watched.
        monitors(besides: id, showing: path).forEach { $0.changed(path) }
    }

    func changed(_ path: String) { monitors(showing: path).forEach { $0.changed(path) } }
}

/// Tells when a name in a folder appears, disappears or changes. Not when a file inside gets another size or date.
final class FolderWatch: @unchecked Sendable {
    private let source: DispatchSourceFileSystemObject
    /// False: the folder itself is gone or renamed, its path may belong to another one now. Main thread only.
    private(set) var isAlive = true

    /// Nil: the folder cannot be opened. Asks the disk.
    init?(_ path: String, onChange: @escaping () -> Void) {
        let fd = open(path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename, .revoke], queue: .main)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            if !self.source.data.intersection([.delete, .rename, .revoke]).isEmpty {
                self.isAlive = false
                self.source.cancel()
            }
            onChange()
        }
        source.resume()
    }

    func cancel() {
        isAlive = false
        source.cancel()
    }
}
