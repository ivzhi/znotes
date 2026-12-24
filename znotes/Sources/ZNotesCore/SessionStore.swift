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

    public init(frame: [Double]? = nil, tabs: [TabState], activeTabIndex: Int = 0,
                bottomPanel: PanelState = PanelState(), sidePanel: PanelState = PanelState(),
                console: ConsoleState? = nil) {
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
    public var isDirty: Bool
    /// Contents live in `tabs/<id>.txt` (untitled or modified tabs). Clean file tabs are re-read from disk.
    public var hasContent: Bool
    public var encoding: TextEncoding
    public var hasBOM: Bool
    public var lineEnding: LineEnding
    /// UTF-16 location and length of the selection.
    public var selection: [Int]
    public var scrollY: Double
    /// Version of the file on disk that the tab was based on.
    public var fingerprint: FileFingerprint?
    /// Indent chosen by the user for this tab; nil while it follows the file and the default.
    public var indent: IndentStyle?
    /// `LanguageChoice.token` of the language chosen by the user for this tab; nil while it follows the extension.
    public var language: String?
    /// "Monospaced Font" of the tab; nil (sessions written before the two fonts) means on.
    public var monospaced: Bool?
    /// Plugin state of this tab, keyed by plugin id (optional: older sessions have none).
    public var plugins: [String: TabPluginState]?

    public init(id: UUID = UUID(), filePath: String? = nil, untitledNumber: Int? = nil, isDirty: Bool = false,
                hasContent: Bool = false, encoding: TextEncoding = .utf8, hasBOM: Bool = false,
                lineEnding: LineEnding = .lf, selection: [Int] = [0, 0], scrollY: Double = 0,
                fingerprint: FileFingerprint? = nil, indent: IndentStyle? = nil, plugins: [String: TabPluginState]? = nil,
                monospaced: Bool? = nil, language: String? = nil) {
        self.language = language
        self.monospaced = monospaced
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
    /// Opaque `doc_state` bytes (≤ 4 KB), base64.
    public var docState: String?
    /// Panels the plugin showed in this tab (nil: none, and in sessions written before panels existed).
    public var panels: [TabPanelState]?

    public init(attached: Bool? = nil, docState: String? = nil, panels: [TabPanelState]? = nil) {
        self.attached = attached
        self.docState = docState
        self.panels = panels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        attached = try c.decodeIfPresent(Bool.self, forKey: .attached)
        docState = try c.decodeIfPresent(String.self, forKey: .docState)
        panels = try? c.decodeIfPresent([TabPanelState].self, forKey: .panels) // a bad record must not cost the session
    }

    /// Nothing worth keeping in the session.
    public var isEmpty: Bool { attached == nil && docState == nil && panels == nil }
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

/// Session journal in `<root>/session/`: `session.json` plus `tabs/<uuid>.txt` (UTF-8) per unsaved tab.
///
/// Write order keeps the store consistent at every instant:
/// 1. changed content files (atomic each), 2. `session.json` (atomic), 3. removal of content files no tab uses.
public final class SessionStore: @unchecked Sendable {
    public let directory: URL
    public var fullSync: Bool
    private let fm = FileManager.default

    public var journalURL: URL { directory.appendingPathComponent("session.json") }
    public var tabsDirectory: URL { directory.appendingPathComponent("tabs", isDirectory: true) }

    public init(directory: URL, fullSync: Bool = true) {
        self.directory = directory
        self.fullSync = fullSync
    }

    public func contentURL(for id: UUID) -> URL {
        tabsDirectory.appendingPathComponent("\(id.uuidString).txt")
    }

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
        let referenced = Set(state.windows.flatMap { $0.tabs }.filter { $0.hasContent }.map { $0.id })
        let files = (try? fm.contentsOfDirectory(at: tabsDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "txt" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: file) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            if referenced.contains(id) { contents[id] = text } else { orphans[id] = text }
        }
        return LoadedSession(state: state, contents: contents, orphans: orphans, recoveredFromCorruption: corrupted)
    }

    public func write(_ snapshot: SessionSnapshot) throws {
        try fm.createDirectory(at: tabsDirectory, withIntermediateDirectories: true)
        for (id, text) in snapshot.changedContents {
            try AtomicFile.write(Data(text.utf8), to: contentURL(for: id), fullSync: fullSync, preservePermissions: false, followSymlinks: false)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try AtomicFile.write(try encoder.encode(snapshot.state), to: journalURL, fullSync: fullSync, preservePermissions: false, followSymlinks: false)
        removeUnused(keeping: snapshot.liveContentIDs)
    }

    private func removeUnused(keeping live: Set<UUID>) {
        let files = (try? fm.contentsOfDirectory(at: tabsDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            if file.lastPathComponent.hasPrefix(".") && file.pathExtension == "tmp" {
                try? fm.removeItem(at: file) // leftovers of an interrupted write
                continue
            }
            guard file.pathExtension == "txt",
                  let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            if !live.contains(id) { try? fm.removeItem(at: file) }
        }
    }
}
