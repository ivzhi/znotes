import Foundation

/// The order of files in the tree. Folders are always by name.
public enum TreeSort: String, Codable, Sendable, CaseIterable {
    /// Newest or biggest first for all but the name.
    case name, created, modified, size
}

/// What may be shown next to a name, from left to right.
public enum TreeColumn: String, Codable, Sendable, CaseIterable { case created, modified, size }

/// How the columns show the date of a file; one changed today has the time in any format.
public enum TreeDateFormat: Hashable, Sendable {
    /// The order and the separator of macOS, two digits for the day, the month and the year.
    case system
    /// A pattern of `DateFormatter`, made from the user's one.
    case custom(String)

    /// The setting for `system`.
    public static let systemSetting = "system"

    /// `system` (or nothing), or a format such as `YYYY-MM-DD`: the year (YYYY, YY), the month (MM, M) and the day (DD, D), each once, in
    /// any order, with anything but letters and digits around them. Small letters are the same: there is no time here, so
    /// `mm` cannot be minutes. nil: it is not a format.
    public init?(setting: String) {
        if setting.isEmpty || setting == Self.systemSetting { self = .system; return }
        let text = setting.trimmingCharacters(in: .whitespaces)
        guard text.count <= 20 else { return nil }
        var pattern = "", seen = Set<Character>(), rest = text[...]
        while let c = rest.first {
            guard c.isLetter else {
                guard !c.isNumber, !c.isNewline, !c.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
                pattern += c == "'" ? "''" : String(c)
                rest.removeFirst()
                continue
            }
            let letter = Character(c.lowercased().first.map(String.init) ?? "")
            let count = rest.prefix { $0.lowercased() == String(letter) }.count
            switch (letter, count) {
            case ("y", 2), ("y", 4), ("d", 1), ("d", 2): pattern += String(repeating: letter, count: count)
            case ("m", 1), ("m", 2): pattern += String(repeating: "M", count: count)
            default: return nil
            }
            guard seen.insert(letter).inserted else { return nil }
            rest = rest.dropFirst(count)
        }
        guard seen.count == 3 else { return nil }
        self = .custom(pattern)
    }

    /// - style: the short date format of the region, for `system`.
    /// - locale: of the other dates of the interface; gives `system` its calendar and digits. The user's own format always
    ///   has the Gregorian calendar and the digits 0–9.
    public func formatter(style: DateInputStyle, locale: Locale) -> DateFormatter {
        let f = DateFormatter()
        switch self {
        case .system:
            f.locale = locale
            f.dateFormat = style.shortPattern
        case .custom(let pattern):
            f.locale = Locale(identifier: "en_US_POSIX")
            f.calendar = Calendar(identifier: .gregorian)
            f.dateFormat = pattern
        }
        return f
    }
}

/// The tree of folders without its views: what is expanded, in which order rows go and what is on the page. The disk is
/// read by others (`FolderMonitor`) and comes here as listings. Used on the main thread only.
///
/// Folders are named by the path the user went by, links included, so a link to a folder above it is one more level, not
/// a loop: it is read only when the user expands it.
public final class TreeModel {
    public enum OpenState: Sendable { case closed, open, unsaved }

    /// Folders and files of one folder are turned separately: a hundred folders must not hide the open files.
    public enum Section: Sendable { case folders, files }

    public enum Message: Equatable, Sendable {
        /// The disk takes its time.
        case loading
        case failure(DirectoryListing.Failure)
    }

    public enum Row: Equatable, Sendable {
        case entry(path: String, FileEntry, OpenState)
        /// `page` counts from 0.
        case pager(folder: String, Section, page: Int, pages: Int)
        case message(folder: String, Message)

        /// The same for the same thing in the tree, whatever it looks like now.
        public var key: String {
            switch self {
            case .entry(let path, _, _): path
            case .pager(let folder, let section, _, _): folder + (section == .folders ? "\0folders" : "\0files")
            case .message(let folder, _): folder + "\0message"
            }
        }

        /// Nothing the user sees is different.
        public func looksLike(_ other: Row) -> Bool {
            if case .entry(let a, let x, let s) = self, case .entry(let b, let y, let t) = other { return a == b && s == t && x.looksLike(y) }
            return self == other
        }
    }

    public static let pageSizes = 10...100

    public var sort: TreeSort = .name {
        didSet {
            guard oldValue != sort else { return }
            arranged = [:]
            // The first page is the one with the newest or the biggest.
            for folder in pages.keys { pages[folder]?.files = 0 }
        }
    }
    public var columns: Set<TreeColumn> = []
    /// Dates or sizes are on the screen or in the order.
    public var usesStats: Bool { sort != .name || !columns.isEmpty }

    public var showsHidden: Bool { didSet { if oldValue != showsHidden { arranged = [:] } } }
    public var pageSize: Int {
        didSet {
            pageSize = min(max(pageSize, Self.pageSizes.lowerBound), Self.pageSizes.upperBound)
            guard oldValue != pageSize else { return }
            pages = [:]
            listings.values.forEach(goToExpandedFolder)
        }
    }

    /// Expanded folders, the last expanded one at the end. One inside a collapsed folder stays here and is expanded again
    /// together with it. The root is always expanded and not here.
    public private(set) var expanded: [String]
    private var expandedSet: Set<String>
    private var listings: [String: DirectoryListing] = [:]
    private var slow = Set<String>()
    private var pages: [String: (folders: Int, files: Int)] = [:]
    /// Hidden things the tree went to: they are shown whatever the setting says.
    private var revealed: Set<String>
    /// Open files by their real paths; true: with unsaved changes.
    private var open: [String: Bool] = [:]
    private var arranged: [String: (folders: [FileEntry], files: [FileEntry])] = [:]

    public init(expanded: [String] = [], showsHidden: Bool = false, pageSize: Int = 100) {
        var seen = Set<String>()
        self.expanded = expanded.filter { $0.hasPrefix("/") && $0 != FilePath.root && seen.insert($0).inserted }
        expandedSet = seen
        self.showsHidden = showsHidden
        self.pageSize = min(max(pageSize, Self.pageSizes.lowerBound), Self.pageSizes.upperBound)
        // The tree was at these folders before the restart, also at hidden ones.
        revealed = seen
        for path in seen {
            var p = FilePath.parent(path)
            while p != FilePath.root, revealed.insert(p).inserted { p = FilePath.parent(p) }
        }
    }

    // MARK: Changes

    public func isExpanded(_ path: String) -> Bool { path == FilePath.root || expandedSet.contains(path) }

    public func expand(_ path: String) {
        guard path != FilePath.root else { return }
        if !expandedSet.insert(path).inserted { expanded.removeAll { $0 == path } }
        expanded.append(path)
    }

    public func collapse(_ path: String) {
        if expandedSet.remove(path) != nil { expanded.removeAll { $0 == path } }
    }

    public func listing(of folder: String) -> DirectoryListing? { listings[folder] }

    /// False: nothing in the tree looks different.
    @discardableResult
    public func setListing(_ listing: DirectoryListing) -> Bool {
        let path = listing.path, wasSlow = slow.remove(path) != nil
        let old = listings.updateValue(listing, forKey: path)
        readSinceReveal.insert(path)
        if let old, !wasSlow, old.looksLike(listing, stats: usesStats) {
            // Dates and sizes may be other ones.
            arranged[path] = nil
            return false
        }
        arranged[path] = nil
        if old == nil { goToExpandedFolder(in: listing) }
        return true
    }

    /// Dates and sizes of some files are other ones now. False: the folder is not known.
    public func update(_ stats: [String: FileStat], in folder: String) -> Bool {
        guard listings[folder] != nil, !stats.isEmpty else { return false }
        listings[folder]?.update(stats)
        arranged[folder] = nil
        return true
    }

    /// Nothing the user sees is different, with the columns there are.
    public func looksSame(_ a: Row, _ b: Row) -> Bool {
        guard a.looksLike(b) else { return false }
        guard case .entry(_, let x, _) = a, case .entry(_, let y, _) = b else { return true }
        return columns.allSatisfy { column in
            switch column {
            case .created: x.created == y.created
            case .modified: x.modified == y.modified
            case .size: x.size == y.size
            }
        }
    }

    /// A file or folder of the tree has another name now. What is known about it stays; the disk is not asked.
    /// `paths`: other paths of expanded folders that have changed with it (through links).
    public func rename(_ old: String, to new: String, paths: [String: String] = [:]) {
        func moved(_ path: String) -> String { paths[path] ?? FilePath.moved(path, from: old, to: new) }
        func moved<T>(_ values: [String: T]) -> [String: T] {
            Dictionary(values.map { (moved($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
        }
        // The way to another place goes on, by the new name if it leads through this one.
        if let t = target { target = (moved("/" + t.names.joined(separator: "/")).split(separator: "/").map(String.init), t.expandsLast) }
        let parent = FilePath.parent(old)
        let isLink = listings[parent].map { l in (l.folders + l.files).contains { $0.name == FilePath.name(old) && $0.isLink } } ?? false
        if let listing = listings[parent] {
            listings[parent] = listing.renaming(FilePath.name(old), to: FilePath.name(new))
            if !isLink {
                let realOld = FilePath.join(listing.realPath, FilePath.name(old)), realNew = FilePath.join(listing.realPath, FilePath.name(new))
                for (path, inner) in listings where path == old || FilePath.isInside(path, old) {
                    listings[path] = inner.moved(to: path, realPath: FilePath.moved(inner.realPath, from: realOld, to: realNew))
                }
                open = Dictionary(open.map { (FilePath.moved($0.key, from: realOld, to: realNew), $0.value) }, uniquingKeysWith: { $0 || $1 })
            }
        }
        listings = Dictionary(listings.map { path, listing in
            let new = moved(path)
            return (new, new == path ? listing : listing.moved(to: new, realPath: listing.realPath))
        }, uniquingKeysWith: { a, _ in a })
        expanded = expanded.map(moved)
        expandedSet = Set(expanded)
        revealed = Set(revealed.map(moved))
        slow = Set(slow.map(moved))
        pages = moved(pages)
        arranged = [:]
    }

    /// Pages are not in the session: after a restart, or with pages of another size, a big folder starts at the page
    /// where the user was, which is the one with the folder expanded last.
    private func goToExpandedFolder(in listing: DirectoryListing) {
        let folder = listing.path
        guard pages[folder] == nil, listing.folders.count > pageSize,
              let last = expanded.last(where: { FilePath.parent($0) == folder }),
              let i = arrange(folder, listing).folders.firstIndex(where: { $0.name == FilePath.name(last) }) else { return }
        setPage(i / pageSize, of: .folders, in: folder)
    }

    /// The first listing of the folder does not come for a while.
    public func setSlow(_ folder: String) -> Bool { listings[folder] == nil && slow.insert(folder).inserted }

    /// Listings of folders nobody sees are kept only up to a number of them: a folder shows its old contents at once when
    /// it is expanded again.
    public func forgetHiddenListings(limit: Int = 100) {
        guard listings.count > limit else { return }
        let shown = Set(shownFolders)
        for path in listings.keys where !shown.contains(path) {
            listings[path] = nil
            arranged[path] = nil
        }
    }

    /// `files`: real path → has unsaved changes. Returns the folders with other rows now.
    public func setOpen(_ files: [String: Bool]) -> [String] {
        let changed = Set(files.keys).union(open.keys).filter { files[$0] != open[$0] }
        guard !changed.isEmpty else { return [] }
        let parents = Set(changed.map(FilePath.parent))
        open = files
        return listings.values.filter { l in
            parents.contains(l.realPath) || l.files.contains { $0.linkedPath.map(changed.contains) == true }
        }.map { l in
            arranged[l.path] = nil
            return l.path
        }
    }

    public func setPage(_ page: Int, of section: Section, in folder: String) {
        var p = pages[folder] ?? (0, 0)
        let last = pageCount(section, in: folder) - 1
        if section == .folders { p.folders = min(max(0, page), last) } else { p.files = min(max(0, page), last) }
        pages[folder] = p
    }

    // MARK: Rows

    /// What is inside the folder in the tree, from top to bottom.
    public func rows(in folder: String) -> [Row] {
        guard let listing = listings[folder] else { return slow.contains(folder) ? [.message(folder: folder, .loading)] : [] }
        if let failure = listing.failure { return [.message(folder: folder, .failure(failure))] }
        let all = arrange(folder, listing)
        return page(all.folders, .folders, listing) + page(all.files, .files, listing)
    }

    /// The root and the folders whose contents are in the tree now: expanded, on the page, and every folder above too.
    /// Only these may be read from the disk. The last expanded one at the end.
    public var shownFolders: [String] {
        var found = Set<String>()
        func walk(_ folder: String) {
            for case .entry(let path, let entry, _) in rows(in: folder) where entry.kind == .folder && expandedSet.contains(path) {
                found.insert(path)
                walk(path)
            }
        }
        walk(FilePath.root)
        return [FilePath.root] + expanded.filter(found.contains)
    }

    private func page(_ entries: [FileEntry], _ section: Section, _ listing: DirectoryListing) -> [Row] {
        let count = pageCount(entries.count), saved = pages[listing.path] ?? (0, 0)
        let page = min(section == .folders ? saved.folders : saved.files, count - 1)
        let rows = entries.dropFirst(page * pageSize).prefix(pageSize).map {
            Row.entry(path: FilePath.join(listing.path, $0.name), $0, openState($0, listing))
        }
        return count > 1 ? rows + [.pager(folder: listing.path, section, page: page, pages: count)] : rows
    }

    private func pageCount(_ entries: Int) -> Int { max(1, (entries + pageSize - 1) / pageSize) }

    private func pageCount(_ section: Section, in folder: String) -> Int {
        guard let listing = listings[folder] else { return 1 }
        let all = arrange(folder, listing)
        return pageCount(section == .folders ? all.folders.count : all.files.count)
    }

    private func openState(_ e: FileEntry, _ listing: DirectoryListing) -> OpenState {
        guard e.kind != .folder, !open.isEmpty, let real = e.isLink ? e.linkedPath : FilePath.join(listing.realPath, e.name),
              let unsaved = open[real] else { return .closed }
        return unsaved ? .unsaved : .open
    }

    /// The listing is by name already: equal dates and sizes keep that order.
    private func sorted(_ entries: [FileEntry]) -> [FileEntry] {
        let value: (FileEntry) -> Double
        switch sort {
        case .name: return entries
        case .created: value = { $0.created ?? -.infinity }
        case .modified: value = { $0.modified ?? -.infinity }
        case .size: value = { Double($0.size) }
        }
        // Numbers and places are sorted, not the entries with their strings.
        let keys = entries.enumerated().map { (value($0.element), $0.offset) }
        return keys.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }.map { entries[$0.1] }
    }

    /// Without the hidden ones, the open files first.
    private func arrange(_ folder: String, _ listing: DirectoryListing) -> (folders: [FileEntry], files: [FileEntry]) {
        if let done = arranged[folder] { return done }
        // Paths are not put together for every one of ten thousand files.
        let openHere = Set(open.keys.filter { FilePath.parent($0) == listing.realPath }.map(FilePath.name))
        func isOpen(_ e: FileEntry) -> Bool { e.isLink ? e.linkedPath.map { open[$0] != nil } ?? false : openHere.contains(e.name) }
        func isShown(_ e: FileEntry) -> Bool { !e.isHidden || showsHidden || revealed.contains(FilePath.join(folder, e.name)) }
        var first: [FileEntry] = [], rest: [FileEntry] = []
        for e in listing.files {
            if isOpen(e) { first.append(e) } else if isShown(e) { rest.append(e) }
        }
        let result = (folders: listing.folders.filter(isShown), files: sorted(first) + sorted(rest))
        arranged[folder] = result
        return result
    }

    // MARK: Going to a file

    public enum RevealStep: Equatable {
        /// The folder has to be read first; call `continueReveal` again when its listing is there.
        case read(String)
        /// The way is expanded, on the right pages; the row to select, nil when even the first folder is not there.
        case done(String?)
    }

    private var target: (names: [String], expandsLast: Bool)?
    private var readSinceReveal = Set<String>()
    public var isRevealing: Bool { target != nil }

    /// Goes to the path, as far as it exists. `expandsLast`: the path is a folder to look into.
    public func reveal(_ path: String, expandsLast: Bool = false) -> RevealStep {
        target = (path.split(separator: "/").map(String.init), expandsLast)
        readSinceReveal = []
        return continueReveal()
    }

    /// The user did something else in the meantime.
    public func cancelReveal() { target = nil }

    public func continueReveal() -> RevealStep {
        guard let target else { return .done(nil) }
        var folder = FilePath.root
        func finish(_ path: String) -> RevealStep {
            self.target = nil
            return .done(path == FilePath.root ? nil : path)
        }
        for (i, name) in target.names.enumerated() {
            guard let listing = listings[folder] else { return .read(folder) }
            guard let entry = Self.find(name, in: listing) else {
                // The listing may be older than the file.
                if !readSinceReveal.contains(folder) { return .read(folder) }
                return finish(folder)
            }
            let path = FilePath.join(folder, entry.name), isLast = i == target.names.count - 1
            show(entry, at: path, in: folder, listing)
            if entry.kind == .folder, !isLast || target.expandsLast { expand(path) }
            if isLast || entry.kind != .folder { return finish(path) }
            folder = path
        }
        return finish(folder)
    }

    private static func find(_ name: String, in listing: DirectoryListing) -> FileEntry? {
        let all = [listing.folders, listing.files].joined()
        // The name may have been typed in another case than the disk has it.
        return all.first { $0.name == name } ?? all.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private func show(_ entry: FileEntry, at path: String, in folder: String, _ listing: DirectoryListing) {
        if entry.isHidden, revealed.insert(path).inserted { arranged[folder] = nil }
        let section: Section = entry.kind == .folder ? .folders : .files, all = arrange(folder, listing)
        guard let i = (section == .folders ? all.folders : all.files).firstIndex(where: { $0.name == entry.name }) else { return }
        setPage(i / pageSize, of: section, in: folder)
    }
}
