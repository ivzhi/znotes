import Foundation

/// Locations of znotes' own files. `ZNOTES_SUPPORT_DIR` overrides the root (used by tests).
public enum AppPaths {
    public static var supportDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["ZNOTES_SUPPORT_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("znotes", isDirectory: true)
    }

    public static var sessionDirectory: URL { supportDirectory.appendingPathComponent("session", isDirectory: true) }
    public static var settingsFile: URL { supportDirectory.appendingPathComponent("settings.json") }
    public static var recentFile: URL { supportDirectory.appendingPathComponent("recent.json") }
    public static var favoritesFile: URL { supportDirectory.appendingPathComponent("favorites.json") }
}

/// User settings stored as hand-editable JSON. Unknown or missing keys fall back to defaults.
public struct AppSettings: Codable, Equatable, Sendable {
    /// Version of the settings format. A file without it comes from a build before indent migration (see `migrate`).
    public static let currentVersion = 1
    public var settingsVersion = AppSettings.currentVersion
    /// Language of the interface: a code such as "ru", or "system". The value stays as the user wrote it, also when
    /// znotes has no such language (then it is "system"). See `InterfaceLanguage`.
    public var language = InterfaceLanguage.system
    /// Ask "save changes?" on ⌘Q. Off by default: the session restores everything anyway.
    public var askToSaveOnQuit = false
    public var defaultEncoding: TextEncoding = .utf8
    public var defaultLineEnding: LineEnding = .lf
    /// Monospaced font of the editor (and of a terminal without its own); nil: the system monospaced font.
    public var fontName: String? = nil
    /// Main (proportional) font of tabs with "Monospaced Font" off; nil or empty: the system font.
    public var textFontName: String? = nil
    public var fontSize: Double = 13
    public var recentFilesLimit = 15
    public static let recentFilesLimits = 0...100
    /// "system", "light" or "dark".
    public var theme: Theme = .system
    /// Default indent of a tab: spaces (`tabWidth` of them) instead of a tab character.
    public var indentWithSpaces = true
    public var tabWidth = 4
    public static let tabWidths = 1...16
    /// Enter in a list item starts the next item (in tabs without code).
    public var continueLists = true
    /// Tabs with the language JSON are checked while the text is typed.
    public var validateJSON = true
    /// The list of words opens by itself while code is typed.
    public var autoComplete = true
    /// In HTML `>` after an opening tag adds the closing one.
    public var closeHTMLTags = true
    /// A bracket or a quote typed over a selection goes around it instead of replacing it.
    public var surroundSelection = true
    public var showInvisibles = false
    /// The "Escapes" checkbox of the search bar.
    public var searchSpecialCharacters = false
    /// Button bar between the menu and the tabs (View › Button Bar).
    public var showToolbar = true
    /// The folder tree shows hidden files and folders.
    public var showHiddenFiles = false
    /// Files (and folders) of one folder on a page of the folder tree.
    public var treePageSize = 100
    /// The order of files in the folder tree.
    public var treeSort: TreeSort = .name
    /// Columns of the folder tree next to the name.
    public var treeColumns: [TreeColumn] = []
    /// Dates in those columns: "system" or a format such as "YYYY-MM-DD". The value stays as the user wrote it, also when it
    /// is not a format (then it is "system"). See `treeDates`.
    public var treeDateFormat = TreeDateFormat.systemSetting
    public var wrapLines = true
    public var showLineNumbers = true
    /// Points between the text and the edges, left (from the line numbers, if any) and right. See `effectiveTextMargin`.
    public var textMargin = AppSettings.defaultTextMargin
    public static let textMargins = 0...400
    public static let defaultTextMargin = 9
    /// The formatted text of Markdown (WYSIWYG and the preview) is a column in the middle, see `markdownWidth`.
    public var limitMarkdownWidth = false
    public var markdownWidthUnit = MarkdownWidthUnit.characters
    /// The width in each of the units: switching between them keeps both.
    public var markdownWidthCharacters = 80
    public var markdownWidthPercent = 60
    public static let markdownWidthsInCharacters = 40...200
    public static let markdownWidthsInPercent = 20...100
    public var highlightCurrentLine = true
    public var highlightBrackets = true
    public var syntaxHighlighting = true
    /// Editor and terminal colors of both themes (the `colors` section).
    public var colors = ColorSettings()
    /// Embedded terminal (the `terminal` section).
    public var terminal = TerminalSettings()
    /// Per-plugin settings (`"plugins": {"<id>": {...}}`). Kept as raw JSON: unknown plugins and keys survive.
    public var plugins: [String: JSONValue]? = nil

    public enum Theme: String, Codable, Sendable, CaseIterable { case system, light, dark }
    public enum MarkdownWidthUnit: String, Codable, Sendable, CaseIterable { case characters, percent }

    /// The width of the column of formatted Markdown; nil: as wide as the margins let it.
    public var markdownWidth: (unit: MarkdownWidthUnit, value: Int)? {
        guard limitMarkdownWidth else { return nil }
        return (markdownWidthUnit, markdownWidthUnit == .characters ? markdownWidthCharacters : markdownWidthPercent)
    }

    public init() {}

    /// Text inserted by one indent step.
    public var indentUnit: String { defaultIndent.unit }

    /// Indent of tabs where the file does not show one.
    public var defaultIndent: IndentStyle { indentWithSpaces ? .spaces(max(1, tabWidth)) : .tabs }

    public init(from decoder: Decoder) throws {
        let d = AppSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        settingsVersion = (try? c.decodeIfPresent(Int.self, forKey: .settingsVersion)) ?? 0
        language = (try? c.decodeIfPresent(String.self, forKey: .language)) ?? d.language
        askToSaveOnQuit = (try? c.decodeIfPresent(Bool.self, forKey: .askToSaveOnQuit)) ?? d.askToSaveOnQuit
        defaultEncoding = (try? c.decodeIfPresent(TextEncoding.self, forKey: .defaultEncoding)) ?? d.defaultEncoding
        defaultLineEnding = (try? c.decodeIfPresent(LineEnding.self, forKey: .defaultLineEnding)) ?? d.defaultLineEnding
        fontName = (try? c.decodeIfPresent(String.self, forKey: .fontName)) ?? nil
        textFontName = (try? c.decodeIfPresent(String.self, forKey: .textFontName)) ?? nil
        fontSize = FontSettings.clampedSize((try? c.decodeIfPresent(Double.self, forKey: .fontSize)) ?? d.fontSize)
        recentFilesLimit = (try? c.decodeIfPresent(Int.self, forKey: .recentFilesLimit)) ?? d.recentFilesLimit
        recentFilesLimit = min(Self.recentFilesLimits.upperBound, max(Self.recentFilesLimits.lowerBound, recentFilesLimit))
        theme = (try? c.decodeIfPresent(Theme.self, forKey: .theme)) ?? d.theme
        indentWithSpaces = (try? c.decodeIfPresent(Bool.self, forKey: .indentWithSpaces)) ?? d.indentWithSpaces
        tabWidth = min(Self.tabWidths.upperBound, max(Self.tabWidths.lowerBound, (try? c.decodeIfPresent(Int.self, forKey: .tabWidth)) ?? d.tabWidth))
        continueLists = (try? c.decodeIfPresent(Bool.self, forKey: .continueLists)) ?? d.continueLists
        validateJSON = (try? c.decodeIfPresent(Bool.self, forKey: .validateJSON)) ?? d.validateJSON
        autoComplete = (try? c.decodeIfPresent(Bool.self, forKey: .autoComplete)) ?? d.autoComplete
        closeHTMLTags = (try? c.decodeIfPresent(Bool.self, forKey: .closeHTMLTags)) ?? d.closeHTMLTags
        surroundSelection = (try? c.decodeIfPresent(Bool.self, forKey: .surroundSelection)) ?? d.surroundSelection
        showInvisibles = (try? c.decodeIfPresent(Bool.self, forKey: .showInvisibles)) ?? d.showInvisibles
        searchSpecialCharacters = (try? c.decodeIfPresent(Bool.self, forKey: .searchSpecialCharacters)) ?? d.searchSpecialCharacters
        showToolbar = (try? c.decodeIfPresent(Bool.self, forKey: .showToolbar)) ?? d.showToolbar
        showHiddenFiles = (try? c.decodeIfPresent(Bool.self, forKey: .showHiddenFiles)) ?? d.showHiddenFiles
        treePageSize = Self.pageSize((try? c.decodeIfPresent(Double.self, forKey: .treePageSize)) ?? Double(d.treePageSize))
        treeSort = (try? c.decodeIfPresent(TreeSort.self, forKey: .treeSort)) ?? d.treeSort
        // A word znotes does not know costs only itself.
        let columns = (try? c.decodeIfPresent([String].self, forKey: .treeColumns)) ?? []
        treeColumns = TreeColumn.allCases.filter { columns.contains($0.rawValue) }
        treeDateFormat = (try? c.decodeIfPresent(String.self, forKey: .treeDateFormat)) ?? d.treeDateFormat
        wrapLines = (try? c.decodeIfPresent(Bool.self, forKey: .wrapLines)) ?? d.wrapLines
        showLineNumbers = (try? c.decodeIfPresent(Bool.self, forKey: .showLineNumbers)) ?? d.showLineNumbers
        textMargin = (try? c.decodeIfPresent(Int.self, forKey: .textMargin)) ?? d.textMargin
        textMargin = min(Self.textMargins.upperBound, max(Self.textMargins.lowerBound, textMargin))
        limitMarkdownWidth = (try? c.decodeIfPresent(Bool.self, forKey: .limitMarkdownWidth)) ?? d.limitMarkdownWidth
        markdownWidthUnit = (try? c.decodeIfPresent(MarkdownWidthUnit.self, forKey: .markdownWidthUnit)) ?? d.markdownWidthUnit
        markdownWidthCharacters = (try? c.decodeIfPresent(Int.self, forKey: .markdownWidthCharacters)) ?? d.markdownWidthCharacters
        markdownWidthCharacters = min(Self.markdownWidthsInCharacters.upperBound, max(Self.markdownWidthsInCharacters.lowerBound, markdownWidthCharacters))
        markdownWidthPercent = (try? c.decodeIfPresent(Int.self, forKey: .markdownWidthPercent)) ?? d.markdownWidthPercent
        markdownWidthPercent = min(Self.markdownWidthsInPercent.upperBound, max(Self.markdownWidthsInPercent.lowerBound, markdownWidthPercent))
        highlightCurrentLine = (try? c.decodeIfPresent(Bool.self, forKey: .highlightCurrentLine)) ?? d.highlightCurrentLine
        highlightBrackets = (try? c.decodeIfPresent(Bool.self, forKey: .highlightBrackets)) ?? d.highlightBrackets
        syntaxHighlighting = (try? c.decodeIfPresent(Bool.self, forKey: .syntaxHighlighting)) ?? d.syntaxHighlighting
        colors = (try? c.decodeIfPresent(ColorSettings.self, forKey: .colors)) ?? d.colors
        terminal = (try? c.decodeIfPresent(TerminalSettings.self, forKey: .terminal)) ?? d.terminal
        plugins = (try? c.decodeIfPresent([String: JSONValue].self, forKey: .plugins)) ?? nil
    }

    /// The text gets at least so many points between wide margins.
    public static let narrowestText = 160.0

    /// The margin on both sides of a text area `width` points wide. A narrow area shrinks a wide margin so that the text
    /// keeps `narrowestText`, but never below the default one. Without margins there is still one point: the caret is two
    /// points wide and stands on both sides of its place, so the edge would cut a half of it off.
    public static func effectiveTextMargin(_ margin: Int, width: Double) -> Double {
        let room = ((width - narrowestText) / 2).rounded(.down)
        return max(1, min(Double(margin), max(Double(min(margin, defaultTextMargin)), room)))
    }

    public var treeDates: TreeDateFormat { TreeDateFormat(setting: treeDateFormat) ?? .system }

    /// The nearest page size there may be.
    public static func pageSize(_ n: Double) -> Int {
        let r = TreeModel.pageSizes
        return Int(min(max(n.rounded(), Double(r.lowerBound)), Double(r.upperBound)))
    }

    public static func load(from url: URL = AppPaths.settingsFile) -> AppSettings {
        guard let data = try? Data(contentsOf: url) else { return AppSettings() }
        return (try? JSONDecoder().decode(AppSettings.self, from: data)) ?? AppSettings()
    }

    /// One-time upgrade of a file written by an older build (which stored a tab as the default indent):
    /// sets `indentWithSpaces` to true and records `settingsVersion`. Other keys stay as they are; a file that
    /// cannot be read is left alone. Returns true when the file was rewritten.
    @discardableResult
    public static func migrate(at url: URL = AppPaths.settingsFile) -> Bool {
        guard let data = try? Data(contentsOf: url),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        let version = (object["settingsVersion"] as? Int) ?? 0
        guard version < currentVersion else { return false }
        object["indentWithSpaces"] = true
        object["settingsVersion"] = currentVersion
        guard let out = try? JSONSerialization.data(withJSONObject: object,
                                                    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return false }
        return (try? AtomicFile.write(out, to: url, fullSync: false)) != nil
    }

    /// Adds the `colors` section with the default colors to a file written by an older build, so the keys are there to edit.
    /// An existing section (even a partial or wrong one), the other keys and a file that cannot be parsed stay as they are.
    public static func addColorsSection(at url: URL = AppPaths.settingsFile) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? SettingsFile.addSection("colors", ColorSettings().json, at: url)
    }

    /// Writes all settings (pretty-printed, sorted keys) so the file stays easy to edit by hand.
    public func save(to url: URL = AppPaths.settingsFile) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(self) {
            try? AtomicFile.write(data, to: url, fullSync: false)
        }
    }
}

/// Recently opened files, most recent first.
public struct RecentFiles: Sendable {
    public private(set) var paths: [String]
    /// A smaller one shortens the list at once.
    public var limit: Int { didSet { if paths.count > limit { paths.removeLast(paths.count - limit) } } }

    public init(paths: [String] = [], limit: Int = 15) {
        self.paths = paths
        self.limit = limit
    }

    public mutating func add(_ path: String) {
        paths.removeAll { $0 == path }
        paths.insert(path, at: 0)
        if paths.count > limit { paths.removeLast(paths.count - limit) }
    }

    public mutating func clear() { paths.removeAll() }

    /// Files were renamed or moved: old path → new path. True: something changed.
    public mutating func follow(_ moved: [String: String]) -> Bool {
        guard paths.contains(where: { moved[$0] != nil }) else { return false }
        var seen = Set<String>()
        paths = paths.map { moved[$0] ?? $0 }.filter { seen.insert($0).inserted }
        return true
    }

    public static func load(from url: URL = AppPaths.recentFile, limit: Int = 15) -> RecentFiles {
        let paths = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        return RecentFiles(paths: Array(paths.prefix(limit)), limit: limit)
    }

    public func save(to url: URL = AppPaths.recentFile) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(paths) { try? AtomicFile.write(data, to: url, fullSync: false) }
    }
}
