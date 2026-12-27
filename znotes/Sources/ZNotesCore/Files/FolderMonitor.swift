import Foundation

/// Reads the folders of the tree in the background and again when they change. Only the folders given to `show` are ever
/// touched. Used on the main thread; `onListing` and `onSlow` are called there.
public final class FolderMonitor {
    /// Another program may write a lot of files in a row: the folder is read at most this often.
    static let minInterval: TimeInterval = 1
    static let changeDelay: TimeInterval = 0.2
    /// After this time without an answer the user is told that the folder is being read.
    static let slowDelay: TimeInterval = 0.7

    public var onListing: ((DirectoryListing) -> Void)?
    public var onSlow: ((String) -> Void)?
    /// Dates and sizes found by `check`.
    public var onStats: ((String, [String: FileStat]) -> Void)?
    /// A folder on a disk that does not answer is not asked again while the first question waits.
    private var checking = Set<String>()
    /// Folders read so far, for tests.
    public private(set) var readPaths: [String] = []
    public var watchedPaths: Set<String> { watches.paths.intersection(shown) }

    private let read: @Sendable (String) -> DirectoryListing
    private let changedStats: @Sendable ([FileEntry], String) -> [String: FileStat]
    /// Concurrent: a disk that does not answer holds only its own folder.
    private let queue = DispatchQueue(label: "znotes.tree", qos: .userInitiated, attributes: .concurrent)
    private var shown: [String] = []
    /// Shown folders that have been asked for since they are shown.
    private var known = Set<String>()
    /// To be read again after the folder above answers: the folders of a dead disk do not take a thread each.
    private var stale = Set<String>()
    private let watches: FolderWatches
    /// The value: read once more, it has changed in the meantime.
    private var reading: [String: Bool] = [:]
    /// One for each folder being read: it belongs to this reading and not to the next one.
    private var slowTimers: [String: DispatchWorkItem] = [:]
    private var lastRead: [String: Date] = [:]
    private var scheduled: [String: DispatchWorkItem] = [:]

    public init(watches: FolderWatches = .shared, read: @escaping @Sendable (String) -> DirectoryListing = DirectoryListing.read,
                changedStats: @escaping @Sendable ([FileEntry], String) -> [String: FileStat] = DirectoryListing.changedStats) {
        self.watches = watches
        self.read = read
        self.changedStats = changedStats
    }

    deinit { watches.remove(ObjectIdentifier(self)) }

    /// The folders on the screen, the last expanded one at the end. New ones are read; the last ones of
    /// all windows are watched.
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
        unwatchable.formIntersection(all)
        watches.show(folders, for: self)
        for path in folders where !known.contains(path) { start(path) }
        watchMissing()
    }

    /// Folders that got a place among the watched ones are read again, now with a watch.
    func watchMissing() {
        for path in shown where known.contains(path) && watches.isMissing(path) && reading[path] == nil && !stale.contains(path) && !unwatchable.contains(path) {
            start(path)
        }
    }

    /// A folder that cannot be watched (no access, deleted) is not asked again and again.
    private var unwatchable = Set<String>()

    /// Reads all shown folders again, from the root down.
    public func refresh() {
        guard let root = shown.first else { return }
        stale = Set(shown.dropFirst())
        unwatchable = []
        start(root)
    }

    /// Asks about dates and sizes of some entries of a shown folder.
    public func check(_ folder: String, _ entries: [FileEntry]) {
        guard known.contains(folder), !entries.isEmpty, checking.insert(folder).inserted else { return }
        queue.async { [changedStats, weak self] in
            let changed = changedStats(entries, folder)
            DispatchQueue.main.async {
                guard let self else { return }
                self.checking.remove(folder)
                if !changed.isEmpty, self.known.contains(folder) { self.onStats?(folder, changed) }
            }
        }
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
        let needsWatch = watches.startOpening(path), id = ObjectIdentifier(self)
        queue.async { [read, watches, weak self] in
            // Watched first: what changes while the folder is being read is noticed too.
            let watch = needsWatch ? FolderWatch(path) { [weak watches] in watches?.changed(path) } : nil
            let listing = read(path)
            DispatchQueue.main.async {
                if needsWatch { watches.opened(watch, path, by: id) }
                self?.finish(listing, watch, triedToWatch: needsWatch)
            }
        }
        let timer = DispatchWorkItem { [weak self] in
            if let self, self.known.contains(path) { self.onSlow?(path) }
        }
        slowTimers[path] = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.slowDelay, execute: timer)
    }

    private func finish(_ listing: DirectoryListing, _ watch: FolderWatch?, triedToWatch: Bool) {
        let path = listing.path, again = reading.removeValue(forKey: path) ?? false
        slowTimers.removeValue(forKey: path)?.cancel()
        if triedToWatch, watch == nil { unwatchable.insert(path) }
        guard known.contains(path) else { return } // collapsed in the meantime
        onListing?(listing)
        // It got a place among the watched ones during this reading: `watchMissing` leaves such a folder to us.
        let gotAPlace = !triedToWatch && watches.isMissing(path)
        if again || gotAPlace || watch?.isAlive == false { changed(path) }
        for child in shown where stale.contains(child) && FilePath.parent(child) == path { start(child) }
    }

    func changed(_ path: String) {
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
