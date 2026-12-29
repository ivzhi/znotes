import Foundation

// MARK: - Model

public struct SessionState: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public var version: Int = SessionState.currentVersion
    public var windows: [WindowState] = []
    public var activeWindowIndex: Int?

    public init(windows: [WindowState] = [], activeWindowIndex: Int? = nil) {
        self.windows = windows
        self.activeWindowIndex = activeWindowIndex
    }
}

public struct WindowState: Codable, Equatable, Sendable {
    /// x, y, width, height in screen coordinates.
    public var frame: [Double]?
    public var tabs: [TabState]
    public var activeTabIndex: Int
    public var bottomPanel: PanelState
    public var sidePanel: PanelState
    /// Console tabs; nil for sessions written before the console existed.
    public var console: ConsoleState?
    /// Folder tree; nil for sessions written before it existed.
    public var tree: TreeState?

    public init(frame: [Double]? = nil, tabs: [TabState], activeTabIndex: Int = 0,
                bottomPanel: PanelState = PanelState(), sidePanel: PanelState = PanelState(),
                console: ConsoleState? = nil, tree: TreeState? = nil) {
        self.tree = tree
        self.console = console
        self.frame = frame
        self.tabs = tabs
        self.activeTabIndex = activeTabIndex
        self.bottomPanel = bottomPanel
        self.sidePanel = sidePanel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        frame = try c.decodeIfPresent([Double].self, forKey: .frame)
        tabs = try c.decodeIfPresent([TabState].self, forKey: .tabs) ?? []
        activeTabIndex = try c.decodeIfPresent(Int.self, forKey: .activeTabIndex) ?? 0
        bottomPanel = try c.decodeIfPresent(PanelState.self, forKey: .bottomPanel) ?? PanelState()
        sidePanel = try c.decodeIfPresent(PanelState.self, forKey: .sidePanel) ?? PanelState()
        console = try? c.decodeIfPresent(ConsoleState.self, forKey: .console)
        tree = try? c.decodeIfPresent(TreeState.self, forKey: .tree)
    }
}

/// Folder tree on the left of a window. A wrong value costs only itself.
public struct TreeState: Codable, Equatable, Sendable {
    public static let defaultWidth = 220.0
    public static let minWidth = 140.0
    /// The journal is written every second while the user works: it must not grow without end.
    static let maxExpanded = 500

    public var collapsed: Bool
    public var width: Double
    /// Paths of expanded folders, the last expanded one at the end.
    public var expanded: [String]
    /// Opened after the plugin panel. In a window too narrow for both, the one opened last is shown.
    public var openedLast: Bool

    public init(collapsed: Bool = true, width: Double = TreeState.defaultWidth, expanded: [String] = [], openedLast: Bool = true) {
        self.collapsed = collapsed
        self.width = width.isFinite && width >= Self.minWidth && width < 100_000 ? width : Self.defaultWidth
        self.expanded = Array(expanded.suffix(Self.maxExpanded))
        self.openedLast = openedLast
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(collapsed: (try? c.decodeIfPresent(Bool.self, forKey: .collapsed)) ?? true,
                  width: (try? c.decodeIfPresent(Double.self, forKey: .width)) ?? Self.defaultWidth,
                  expanded: (try? c.decodeIfPresent([String].self, forKey: .expanded)) ?? [],
                  openedLast: (try? c.decodeIfPresent(Bool.self, forKey: .openedLast)) ?? true)
    }
}

/// Collapsible panel (bottom console, side plugin panel).
public struct PanelState: Codable, Equatable, Sendable {
    public var collapsed: Bool = true
    public var size: Double = 220

    public init(collapsed: Bool = true, size: Double = 220) {
        self.collapsed = collapsed
        self.size = size
    }
}

public struct TabState: Codable, Equatable, Sendable {
    public var id: UUID
    public var filePath: String?
    public var untitledNumber: Int?
    /// Name of a tab that lost its file to another one; nil for all other tabs and in older sessions.
    public var suggestedName: String?
    public var isDirty: Bool
    /// Contents live in `tabs/` (untitled or modified tabs). Clean file tabs are re-read from disk.
    public var hasContent: Bool
    public var encoding: TextEncoding
    public var hasBOM: Bool
    public var lineEnding: LineEnding
    /// UTF-16 location and length of the selection.
    public var selection: [Int]
    public var scrollY: Double
    /// The same place by its line, exact in big files. Nil in older sessions; older versions read `scrollY`.
    public var top: ScrollAnchor?
    /// Version of the file on disk that the tab was based on.
    public var fingerprint: FileFingerprint?
    /// Indent chosen by the user for this tab; nil while it follows the file and the default.
    public var indent: IndentStyle?
    /// `LanguageChoice.token` of the language chosen by the user for this tab; nil while it follows the extension.
    public var language: String?
    /// "Monospaced Font" of the source; nil (sessions written before the two fonts) means on.
    public var monospaced: Bool?
    /// The same for formatted text (WYSIWYG); nil (sessions written before it had its own choice) means off.
    public var formattedMonospaced: Bool?
    /// Plugin state of this tab, keyed by plugin id (optional: older sessions have none).
    public var plugins: [String: TabPluginState]?
    /// The user chose `lineEnding` for this tab; nil while it follows the file.
    public var lineEndingChosen: Bool?
    /// `selection` counts the text with its own line breaks; nil: the LF-normalized text.
    public var rawOffsets: Bool?

    public init(id: UUID = UUID(), filePath: String? = nil, untitledNumber: Int? = nil, isDirty: Bool = false,
                hasContent: Bool = false, encoding: TextEncoding = .utf8, hasBOM: Bool = false,
                lineEnding: LineEnding = .lf, selection: [Int] = [0, 0], scrollY: Double = 0,
                fingerprint: FileFingerprint? = nil, indent: IndentStyle? = nil, plugins: [String: TabPluginState]? = nil,
                monospaced: Bool? = nil, formattedMonospaced: Bool? = nil, language: String? = nil, lineEndingChosen: Bool? = nil, rawOffsets: Bool? = nil,
                top: ScrollAnchor? = nil, suggestedName: String? = nil) {
        self.suggestedName = suggestedName
        self.top = top
        self.lineEndingChosen = lineEndingChosen
        self.rawOffsets = rawOffsets
        self.language = language
        self.monospaced = monospaced
        self.formattedMonospaced = formattedMonospaced
        self.indent = indent
        self.plugins = plugins
        self.id = id
        self.filePath = filePath
        self.untitledNumber = untitledNumber
        self.isDirty = isDirty
        self.hasContent = hasContent
        self.encoding = encoding
        self.hasBOM = hasBOM
        self.lineEnding = lineEnding
        self.selection = selection
        self.scrollY = scrollY
        self.fingerprint = fingerprint
    }
}

/// A plugin's state in one tab.
public struct TabPluginState: Codable, Equatable, Sendable {
    /// Attached by hand ("Plugins › X › Enable for This Tab"); nil for automatic activation.
    public var attached: Bool?
    /// Attached by a command for any tab, until the tab is closed.
    public var attachedByCommand: Bool?
    /// Opaque `doc_state` bytes (≤ 4 KB), base64.
    public var docState: String?
    /// Panels the plugin showed in this tab (nil: none, and in sessions written before panels existed).
    public var panels: [TabPanelState]?

    public init(attached: Bool? = nil, attachedByCommand: Bool? = nil, docState: String? = nil, panels: [TabPanelState]? = nil) {
        self.attached = attached
        self.attachedByCommand = attachedByCommand
        self.docState = docState
        self.panels = panels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        attached = try c.decodeIfPresent(Bool.self, forKey: .attached)
        attachedByCommand = try? c.decodeIfPresent(Bool.self, forKey: .attachedByCommand)
        docState = try c.decodeIfPresent(String.self, forKey: .docState)
        panels = try? c.decodeIfPresent([TabPanelState].self, forKey: .panels) // a bad record must not cost the session
    }

    /// Nothing worth keeping in the session.
    public var isEmpty: Bool { attached == nil && attachedByCommand == nil && docState == nil && panels == nil }
}

/// A plugin panel of one tab.
public struct TabPanelState: Codable, Equatable, Sendable {
    /// Stable id inside the plugin.
    public var id: String
    /// "side" or "split".
    public var kind: String
    /// "left" or "right".
    public var edge: String
    public var visible: Bool
    /// Width in points; 0 = the default of its kind.
    public var size: Double

    public init(id: String, kind: String, edge: String, visible: Bool, size: Double) {
        self.id = id
        self.kind = kind
        self.edge = edge
        self.visible = visible
        self.size = size
    }
}

/// What was found on disk at startup.
public struct LoadedSession: Sendable {
    public var state: SessionState
    /// Contents of tabs keyed by tab id.
    public var contents: [UUID: String]
    /// Content files not referenced by `state` (e.g. a tab created moments before a crash). Never discarded silently.
    public var orphans: [UUID: String]
    /// The journal was unreadable and has been moved aside.
    public var recoveredFromCorruption: Bool
    /// Tabs whose text could not be put into a file of its own (a full disk): it has to be written again.
    public var unwritten: Set<UUID> = []
}

/// A consistent picture of the session to persist.
public struct SessionSnapshot: Sendable {
    public var state: SessionState
    /// Tab contents that changed since the last write.
    public var changedContents: [UUID: String]
    /// Ids whose content files must be kept; all others are removed after the journal is written.
    public var liveContentIDs: Set<UUID>

    public init(state: SessionState, changedContents: [UUID: String], liveContentIDs: Set<UUID>) {
        self.state = state
        self.changedContents = changedContents
        self.liveContentIDs = liveContentIDs
    }
}

// MARK: - Store

/// Session journal in `<root>/session/`: `session.json` plus one UTF-8 content file per unsaved tab.
///
/// The name of a content file tells what is in it, so it stays right whatever journal lies next to it:
/// - `tabs/<uuid>.txt`: LF-normalized text, the line ending is `TabState.lineEnding`;
/// - `tabs/<uuid>.text`: the text with its own line breaks. Written when `preservesLineEndings` is on,
///   and then it wins over a `.txt` of the same tab, unless that one is newer: then an older version of the app ran
///   in between, and both texts are kept (`separateOlderVersionEdits`).
///
/// Write order keeps the store consistent at every instant:
/// 1. changed content files (atomic each), 2. `session.json` (atomic), 3. removal of content files no tab uses.
public final class SessionStore: @unchecked Sendable {
    public let directory: URL
    public var fullSync: Bool
    /// On in the app: contents are `.text` files, and `.txt` sessions are upgraded. Off: LF-normalized `.txt` files, as
    /// the versions before it wrote them (tests play such a version).
    public let preservesLineEndings: Bool
    private let fm = FileManager.default
    /// Called after every change on disk; tests throw from it to stop a write halfway.
    var didChangeDisk: () throws -> Void = {}

    public var journalURL: URL { directory.appendingPathComponent("session.json") }
    public var tabsDirectory: URL { directory.appendingPathComponent("tabs", isDirectory: true) }

    public init(directory: URL, fullSync: Bool = true, preservesLineEndings: Bool = false) {
        self.directory = directory
        self.fullSync = fullSync
        self.preservesLineEndings = preservesLineEndings
    }

    /// The content file this store writes.
    public func contentURL(for id: UUID) -> URL {
        contentURL(for: id, extension: preservesLineEndings ? Self.rawExtension : Self.lfExtension)
    }

    private func contentURL(for id: UUID, extension ext: String) -> URL {
        tabsDirectory.appendingPathComponent("\(id.uuidString).\(ext)")
    }

    private static let lfExtension = "txt"
    private static let rawExtension = "text"

    public func load() -> LoadedSession {
        var state = SessionState()
        var corrupted = false
        if let data = try? Data(contentsOf: journalURL) {
            if let decoded = try? JSONDecoder().decode(SessionState.self, from: data) {
                state = decoded
            } else {
                corrupted = true
                let aside = directory.appendingPathComponent("session.corrupt-\(Int(Date().timeIntervalSince1970)).json")
                try? fm.moveItem(at: journalURL, to: aside)
            }
        }
        var contents: [UUID: String] = [:]
        var orphans: [UUID: String] = [:]
        let tabs = Self.tabsByID(state)
        for (id, text) in readContents(tabs: tabs) {
            if tabs[id]?.hasContent == true { contents[id] = text } else { orphans[id] = text }
        }
        var unwritten = Set<UUID>()
        if preservesLineEndings {
            unwritten = separateOlderVersionEdits(tabs: tabs, contents: &contents, orphans: &orphans)
            moveSelections(in: &state, to: contents)
        }
        return LoadedSession(state: state, contents: contents, orphans: orphans, recoveredFromCorruption: corrupted,
                             unwritten: unwritten)
    }

    /// An older version does not see `.text`: it leaves the file alone and writes its own `.txt` for the same tab.
    /// Both texts are kept, and no text shares its id with a tab it does not belong to. Returns `LoadedSession.unwritten`.
    private func separateOlderVersionEdits(tabs: [UUID: TabState], contents: inout [UUID: String],
                                           orphans: inout [UUID: String]) -> Set<UUID> {
        var unwritten = Set<UUID>()
        func detach(_ text: String, of tab: UUID, from file: URL) {
            // Killed after the copy, before the original was removed: the copy is already there.
            if orphans.contains(where: { tabs[$0.key] == nil && $0.value.utf8.elementsEqual(text.utf8) }), remove(file) { return }
            let id = UUID()
            orphans[id] = text
            if !move(text, from: file, to: id) { unwritten.formUnion([tab, id]) }
        }
        for (id, tab) in tabs {
            let raw = contentURL(for: id, extension: Self.rawExtension), lf = contentURL(for: id, extension: Self.lfExtension)
            var file = modified(raw) != nil ? raw : lf
            // An interrupted upgrade leaves a `.txt` older than the `.text` made from it.
            if let rawDate = modified(raw), let lfDate = modified(lf), lfDate > rawDate,
               let rawText = try? String(decoding: Data(contentsOf: raw), as: UTF8.self),
               let lfText = try? Self.upgraded(String(decoding: Data(contentsOf: lf), as: UTF8.self), tab) {
                // The journal tells whose tab it is: its fingerprint and selection belong to that text.
                let tabHasRaw = tab.rawOffsets == true
                let own = tabHasRaw ? rawText : lfText
                if tab.hasContent { contents[id] = own } else { orphans[id] = own }
                file = tabHasRaw ? raw : lf
                detach(tabHasRaw ? lfText : rawText, of: id, from: tabHasRaw ? lf : raw)
            }
            // The older version read the file of the tab again and made it clean: the text is not the tab's any more.
            if let text = orphans.removeValue(forKey: id) {
                detach(text, of: id, from: file)
            }
        }
        return unwritten
    }

    private func modified(_ url: URL) -> Date? {
        (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func remove(_ file: URL) -> Bool { (try? fm.removeItem(at: file)) != nil }

    /// The copy is written before the original is removed: a crash in between leaves two, never none.
    private func move(_ text: String, from file: URL, to id: UUID) -> Bool {
        do {
            try writeContent(text, for: id)
            try fm.removeItem(at: file)
            try didChangeDisk()
            return true
        } catch {
            NSLog("znotes: cannot separate the texts of a tab: \(error.localizedDescription)")
            return false
        }
    }

    private static func tabsByID(_ state: SessionState) -> [UUID: TabState] {
        Dictionary(state.windows.flatMap { $0.tabs }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func readContents(tabs: [UUID: TabState]) -> [UUID: String] {
        var result: [UUID: String] = [:]
        let files = (try? fm.contentsOfDirectory(at: tabsDirectory, includingPropertiesForKeys: nil)) ?? []
        // `.text` first: a `.txt` next to it is what the upgrade has not removed yet.
        let extensions = preservesLineEndings ? [Self.rawExtension, Self.lfExtension] : [Self.lfExtension]
        for ext in extensions {
            for file in files where file.pathExtension == ext {
                guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), result[id] == nil,
                      let data = try? Data(contentsOf: file) else { continue }
                var text = String(decoding: data, as: UTF8.self)
                if preservesLineEndings, ext == Self.lfExtension { text = Self.upgraded(text, tabs[id]) }
                result[id] = text
            }
        }
        return result
    }

    /// The text of a `.txt` file with the line breaks that saving it would have written.
    private static func upgraded(_ text: String, _ tab: TabState?) -> String {
        // LF too: the editor of older versions could hold a CR (a plugin edit, dragged text), and saving removed it.
        guard let ending = tab?.lineEnding else { return text }
        return TextCodec.convertLineEndings(text, to: ending) ?? text // never cancelled
    }

    /// Selections of an older journal count LF-normalized text. Clean file tabs have no text here:
    /// whoever reads the file moves their selections with `TextCodec.selection(_:fromLFTo:)`.
    private func moveSelections(in state: inout SessionState, to contents: [UUID: String]) {
        for w in state.windows.indices {
            for t in state.windows[w].tabs.indices {
                let tab = state.windows[w].tabs[t]
                guard tab.rawOffsets != true, let text = contents[tab.id] else { continue }
                state.windows[w].tabs[t].selection = TextCodec.selection(tab.selection, fromLFTo: text)
                state.windows[w].tabs[t].rawOffsets = true
            }
        }
    }

    public func write(_ snapshot: SessionSnapshot) throws {
        try fm.createDirectory(at: tabsDirectory, withIntermediateDirectories: true)
        for (id, text) in snapshot.changedContents {
            try writeContent(text, for: id)
        }
        if preservesLineEndings { try upgradeContents(snapshot) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try AtomicFile.write(try encoder.encode(snapshot.state), to: journalURL, fullSync: fullSync, preservePermissions: false, followSymlinks: false)
        try didChangeDisk()
        try removeUnused(keeping: snapshot.liveContentIDs)
    }

    private func writeContent(_ text: String, for id: UUID) throws {
        try AtomicFile.write(Data(text.utf8), to: contentURL(for: id), fullSync: fullSync, preservePermissions: false, followSymlinks: false)
        try didChangeDisk()
    }

    /// Unchanged tabs that still have only a `.txt` get their `.text` before the journal is replaced:
    /// the `.txt` needs the line ending of the journal on disk, and the new one may name another.
    private func upgradeContents(_ snapshot: SessionSnapshot) throws {
        let pending = snapshot.liveContentIDs.filter {
            !fm.fileExists(atPath: contentURL(for: $0).path)
                && fm.fileExists(atPath: contentURL(for: $0, extension: Self.lfExtension).path)
        }
        guard !pending.isEmpty else { return }
        let onDisk = (try? Data(contentsOf: journalURL)).flatMap { try? JSONDecoder().decode(SessionState.self, from: $0) }
        // Without a readable journal the text stays as `load()` gave it out.
        let tabs = Self.tabsByID(onDisk ?? SessionState())
        for id in pending {
            // An unreadable file stays where it is: it is removed only once there is a `.text`.
            guard let data = try? Data(contentsOf: contentURL(for: id, extension: Self.lfExtension)) else { continue }
            try writeContent(Self.upgraded(String(decoding: data, as: UTF8.self), tabs[id]), for: id)
        }
    }

    private func removeUnused(keeping live: Set<UUID>) throws {
        let files = (try? fm.contentsOfDirectory(at: tabsDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            if file.lastPathComponent.hasPrefix(".") && file.pathExtension == "tmp" {
                try? fm.removeItem(at: file) // leftovers of an interrupted write
                continue
            }
            let ext = file.pathExtension
            guard ext == Self.lfExtension || (preservesLineEndings && ext == Self.rawExtension),
                  let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            let replaced = preservesLineEndings && ext == Self.lfExtension && fm.fileExists(atPath: contentURL(for: id).path)
            if !live.contains(id) || replaced {
                try? fm.removeItem(at: file)
                try didChangeDisk()
            }
        }
    }
}
