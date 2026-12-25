import Foundation

/// Folders the user keeps on top of the tree, in the order they were added. Kept in `favorites.json`.
public struct Favorites: Equatable, Sendable {
    public private(set) var paths: [String]
    /// False: there is a file that could neither be read nor set aside, so nothing is written over it.
    private var canSave = true

    public init(paths: [String] = []) {
        var seen = Set<String>()
        self.paths = paths.filter { $0.hasPrefix("/") && seen.insert($0).inserted }
    }

    public func contains(_ path: String) -> Bool { paths.contains(path) }

    public mutating func add(_ path: String) {
        if !contains(path) { paths.append(path) }
    }

    public mutating func remove(_ path: String) { paths.removeAll { $0 == path } }

    /// A folder was renamed or moved: its own path and the paths inside it follow. True: something changed.
    @discardableResult
    public mutating func replace(_ old: String, with new: String) -> Bool {
        let before = paths
        var seen = Set<String>()
        paths = paths.map { path in
            if path == old { return new }
            return FilePath.isInside(path, old) ? new + path.dropFirst(old.count) : path
        }.filter { seen.insert($0).inserted }
        return paths != before
    }

    /// A damaged file is set aside as `favorites.corrupt-<time>.json`, not lost.
    public static func load(from url: URL = AppPaths.favoritesFile) -> Favorites {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return Favorites() }
        if let data = try? Data(contentsOf: url), let paths = try? JSONDecoder().decode([String].self, from: data) {
            return Favorites(paths: paths)
        }
        let aside = url.deletingLastPathComponent()
            .appendingPathComponent("favorites.corrupt-\(Int(Date().timeIntervalSince1970 * 1000)).json")
        var empty = Favorites()
        empty.canSave = (try? fm.moveItem(at: url, to: aside)) != nil
        return empty
    }

    public func save(to url: URL = AppPaths.favoritesFile) {
        guard canSave else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(paths) { try? AtomicFile.write(data, to: url, fullSync: false) }
    }
}
