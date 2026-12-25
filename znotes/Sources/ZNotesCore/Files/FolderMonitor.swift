import Foundation

/// Reads the folders of the tree in the background and again when they change. Only the folders given to `show` are ever
/// touched. Used on the main thread; `onListing` and `onSlow` are called there.
public final class FolderMonitor {
    /// Every watched folder takes a file descriptor. The others are read again by `refresh`.
    public static let watchLimit = 64
    /// Another program may write a lot of files in a row: the folder is read at most this often.
    static let minInterval: TimeInterval = 1
    static let changeDelay: TimeInterval = 0.2
    /// After this time without an answer the user is told that the folder is being read.
    static let slowDelay: TimeInterval = 0.7

    public var onListing: ((DirectoryListing) -> Void)?
    public var onSlow: ((String) -> Void)?
    /// Folders read so far, for tests.
    public private(set) var readPaths: [String] = []
    public var watchedPaths: Set<String> { Set(watches.keys) }

    private let read: @Sendable (String) -> DirectoryListing
    /// Concurrent: a disk that does not answer holds only its own folder.
    private let queue = DispatchQueue(label: "znotes.tree", qos: .userInitiated, attributes: .concurrent)
    private var shown: [String] = []
    private var wanted = Set<String>()
    /// Shown folders that have been asked for since they are shown.
    private var known = Set<String>()
    /// To be read again after the folder above answers: the folders of a dead disk do not take a thread each.
    private var stale = Set<String>()
    private var watches: [String: Watch] = [:]
    /// The value: read once more, it has changed in the meantime.
    private var reading: [String: Bool] = [:]
    private var lastRead: [String: Date] = [:]
    private var scheduled: [String: DispatchWorkItem] = [:]

    public init(read: @escaping @Sendable (String) -> DirectoryListing = DirectoryListing.read) { self.read = read }

    deinit { watches.values.forEach { $0.cancel() } }

    /// The folders on the screen, the last expanded one at the end. New ones are read; the last ones are watched.
    public func show(_ folders: [String]) {
        shown = folders
        let all = Set(folders)
        known.formIntersection(all)
        stale.formIntersection(all)
        lastRead = lastRead.filter { all.contains($0.key) }
        for (path, work) in scheduled where !all.contains(path) {
            work.cancel()
            scheduled[path] = nil
        }
        wanted = Set(folders.suffix(Self.watchLimit))
        for (path, watch) in watches where !wanted.contains(path) {
            watch.cancel()
            watches[path] = nil
        }
        for path in folders where !known.contains(path) || (wanted.contains(path) && watches[path] == nil && reading[path] == nil && !stale.contains(path)) {
            // A folder that cannot be watched (no access, deleted) is not asked again and again.
            if known.contains(path), unwatchable.contains(path) { continue }
            start(path)
        }
        unwatchable.formIntersection(all)
    }

    private var unwatchable = Set<String>()

    /// Reads all shown folders again, from the root down.
    public func refresh() {
        guard let root = shown.first else { return }
        stale = Set(shown.dropFirst())
        unwatchable = []
        start(root)
    }

    /// Reads one shown folder again.
    public func reload(_ path: String) { start(path) }

    /// Nothing is shown: no folder is read or watched any more.
    public func stop() {
        stale = []
        show([])
    }

    private func start(_ path: String) {
        known.insert(path)
        stale.remove(path)
        scheduled.removeValue(forKey: path)?.cancel()
        if reading[path] != nil { reading[path] = true; return }
        reading[path] = false
        lastRead[path] = Date()
        readPaths.append(path)
        let needsWatch = wanted.contains(path) && watches[path]?.isAlive != true
        queue.async { [read, weak self] in
            // Watched first: what changes while the folder is being read is noticed too.
            let watch = needsWatch ? Watch(path) { [weak self] in self?.changed(path) } : nil
            let listing = read(path)
            DispatchQueue.main.async {
                guard let self else { watch?.cancel(); return }
                self.finish(listing, watch, triedToWatch: needsWatch)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.slowDelay) { [weak self] in
            if let self, self.reading[path] != nil, self.known.contains(path) { self.onSlow?(path) }
        }
    }

    private func finish(_ listing: DirectoryListing, _ watch: Watch?, triedToWatch: Bool) {
        let path = listing.path, again = reading.removeValue(forKey: path) ?? false
        if let watch {
            if wanted.contains(path) {
                watches.updateValue(watch, forKey: path)?.cancel()
            } else { watch.cancel() }
        } else if triedToWatch { unwatchable.insert(path) }
        guard known.contains(path) else { return } // collapsed in the meantime
        onListing?(listing)
        if again || watch?.isAlive == false { changed(path) }
        for child in shown where stale.contains(child) && FilePath.parent(child) == path { start(child) }
    }

    private func changed(_ path: String) {
        guard known.contains(path), scheduled[path] == nil else { return }
        if reading[path] != nil { reading[path] = true; return }
        let since = lastRead[path].map { -$0.timeIntervalSinceNow } ?? .infinity
        let work = DispatchWorkItem { [weak self] in
            self?.scheduled[path] = nil
            self?.start(path)
        }
        scheduled[path] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(Self.changeDelay, Self.minInterval - since), execute: work)
    }
}

/// Tells when a name in a folder appears, disappears or changes. Not when a file inside gets another size or date.
private final class Watch: @unchecked Sendable {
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
