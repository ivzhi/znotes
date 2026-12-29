import Foundation

/// Marker for the terminal view: the window sends keys to it unfiltered (see `KeyRoute`).
public protocol ConsoleFocusMarker: AnyObject {}

/// Inputs of a console panel.
public struct ConsoleContext {
    public var settings: TerminalSettings
    /// Editor font, used when the terminal has no font of its own.
    public var editorFontName: String?
    public var editorFontSize: Double
    /// Terminal colors of both themes.
    public var colors: ColorSettings
    /// Tabs to restore (nil → a single tab in `defaultCwd`).
    public var restored: ConsoleState?
    /// Folder of the active document, or home.
    public var defaultCwd: () -> String
    public var appVersion: String
    public var localeIdentifier: String
    /// Files dropped on the terminal make znotes the active program. Not in tests: the keys somebody types on this
    /// computer meanwhile would go to the terminal of the test.
    public var activatesAppOnDrop: Bool

    public init(settings: TerminalSettings, colors: ColorSettings = ColorSettings(), editorFontName: String?, editorFontSize: Double, restored: ConsoleState?,
                defaultCwd: @escaping () -> String, appVersion: String, localeIdentifier: String, activatesAppOnDrop: Bool = true) {
        self.settings = settings
        self.colors = colors
        self.editorFontName = editorFontName
        self.editorFontSize = editorFontSize
        self.restored = restored
        self.defaultCwd = defaultCwd
        self.appVersion = appVersion
        self.localeIdentifier = localeIdentifier
        self.activatesAppOnDrop = activatesAppOnDrop
    }
}

/// One tab as seen by the test dump and by the quit confirmation.
public struct ConsoleTabInfo {
    public var cwd: String
    public var shellPid: Int32
    public var foregroundPid: Int32
    public var foregroundName: String?
    public var title: String
    public var alive: Bool
    public var busy: Bool
    public var shellStartedAt: Double?

    public init(cwd: String, shellPid: Int32, foregroundPid: Int32, foregroundName: String?, title: String, alive: Bool,
                busy: Bool, shellStartedAt: Double?) {
        self.cwd = cwd; self.shellPid = shellPid; self.foregroundPid = foregroundPid; self.foregroundName = foregroundName
        self.title = title; self.alive = alive; self.busy = busy; self.shellStartedAt = shellStartedAt
    }
}

/// The bottom panel of one window. Implemented by ZNotesTerminal; the app never touches SwiftTerm directly.
public protocol ConsolePanel: AnyObject {
    /// The panel's `NSView` (kept `AnyObject` so ZNotesCore stays free of AppKit).
    var view: AnyObject { get }
    /// Tabs, cwd or active tab changed: the session journal should be written.
    var onChange: (() -> Void)? { get set }
    /// The last tab was closed (`exit`): the panel should collapse.
    var onLastTabClosed: (() -> Void)? { get set }
    /// The ⌃-collapse button was pressed.
    var onCollapseRequested: (() -> Void)? { get set }
    /// The text selection of some terminal tab changed (the button bar enables Copy by it).
    var onSelectionChange: (() -> Void)? { get set }
    /// Files dropped on the terminal were not inserted, because a path has a control character.
    var onFilesRejected: (() -> Void)? { get set }
    /// A link was ⌘-clicked. The panel itself opens nothing; nil: the link is not one to open.
    var onOpenLink: ((TerminalLink?) -> Void)? { get set }
    var state: ConsoleState { get }
    var tabInfos: [ConsoleTabInfo] { get }
    var activeIndex: Int { get }
    /// Creates shells for the restored tabs (lazily, on first show).
    func startIfNeeded()
    func newTab(cwd: String?)
    func closeActiveTab()
    func selectTab(_ index: Int)
    /// Reads the real cwd of every shell and reports changes through `onChange`.
    func pollCwd()
    func focus()
    func applySettings(_ context: ConsoleContext)
    func send(text: String)
    var activeText: String { get }
    /// The last `rows` terminal rows of the active tab (cheap enough to poll while output floods in).
    func activeTail(rows: Int) -> String
    /// SIGHUP, shared deadline, SIGKILL. Used when the window closes.
    func terminateAll()
}

/// What ZNotesTerminal provides. Installed once at launch by `ZNotesTerminal.install()`.
public struct ConsoleBackend {
    public var makePanel: (ConsoleContext) -> ConsolePanel
    /// Terminates every shell of every window with one shared deadline.
    public var terminateAll: () -> Void
    /// Tabs (over all windows) whose foreground process is not the shell itself, as "name (pid)".
    public var busyDescriptions: () -> [String]

    public init(makePanel: @escaping (ConsoleContext) -> ConsolePanel, terminateAll: @escaping () -> Void,
                busyDescriptions: @escaping () -> [String]) {
        self.makePanel = makePanel
        self.terminateAll = terminateAll
        self.busyDescriptions = busyDescriptions
    }
}

public enum Console {
    public static var backend: ConsoleBackend?
}
