import Foundation

/// Every setting the user may change: its key in settings.json, its section of the settings window and when a change
/// takes effect. A test compares it with the fields of `AppSettings`, another one with the controls of the window.
public enum SettingsCatalog {
    /// In the order of the list in the window.
    public enum Section: String, CaseIterable, Sendable { case general, fonts, colors, editor, tree, terminal, plugins }

    public enum Effect: Sendable { case atOnce, newTabs, newFiles, newWindows, nextUse, restart }

    public struct Entry: Equatable, Sendable {
        public let path: [String]
        public let section: Section
        public let effect: Effect

        /// Such as "terminal.shell".
        public var id: String { path.joined(separator: ".") }

        /// The value in the settings encoded by `json`; an empty one is null.
        public func value(in json: JSONValue) -> JSONValue {
            path.reduce(json) { $0[$1] ?? .null }
        }

        public var defaultValue: JSONValue { value(in: SettingsCatalog.defaults) }

        /// Has the setting another value than a new installation? An empty name of a font is the same as none, a
        /// language that cannot be one the same as "system".
        public func isChanged(in json: JSONValue) -> Bool {
            let value = value(in: json)
            if value == defaultValue || value == .string("") && defaultValue == .null { return false }
            return id != "language" || value.stringValue.flatMap { LanguageTag($0) } != nil
        }
    }

    /// Keys of settings.json that are not settings of the window: the version of the file, the settings of plugins (the
    /// plugin manager has them).
    public static let notSettings = ["settingsVersion", "plugins"]

    public static let entries: [Entry] =
        entries(.general, ["language"], .restart)
        + entries(.general, ["theme", "askToSaveOnQuit", "recentFilesLimit", "showToolbar"])
        + entries(.fonts, ["textFontName", "fontName", "fontSize", "terminal.fontName", "terminal.fontSize"])
        + entries(.colors, ["light", "dark"].flatMap { theme in
            ["editorBackground", "editorText", "terminalBackground", "terminalText", "terminalAnsi"].map { "colors.\(theme).\($0)" }
        })
        + entries(.editor, ["wrapLines", "showLineNumbers", "textMargin", "limitMarkdownWidth", "markdownWidthUnit",
                            "markdownWidthCharacters", "markdownWidthPercent", "showInvisibles", "highlightCurrentLine",
                            "highlightBrackets", "syntaxHighlighting", "indentWithSpaces", "tabWidth"])
        + entries(.editor, ["defaultEncoding", "defaultLineEnding"], .newFiles)
        + entries(.editor, ["continueLists", "validateJSON", "autoComplete", "closeHTMLTags", "surroundSelection"])
        + entries(.editor, ["searchSpecialCharacters"], .newWindows)
        + entries(.tree, ["showHiddenFiles", "treePageSize", "treeSort", "treeColumns", "treeDateFormat"])
        + entries(.terminal, ["terminal.shell", "terminal.shellArgs", "terminal.env", "terminal.scrollbackLines"], .newTabs)
        + entries(.terminal, ["terminal.optionAsMeta", "terminal.allowClipboardWrite"])
        + entries(.terminal, ["terminal.externalTerminal"], .nextUse)

    public static func entry(_ id: String) -> Entry? { entries.first { $0.id == id } }

    /// The settings as they are in settings.json.
    public static func json(_ settings: AppSettings) -> JSONValue {
        (try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(settings))) ?? .object([:])
    }

    private static let defaults = json(AppSettings())

    private static func entries(_ section: Section, _ ids: [String], _ effect: Effect = .atOnce) -> [Entry] {
        ids.map { Entry(path: $0.split(separator: ".").map(String.init), section: section, effect: effect) }
    }
}
