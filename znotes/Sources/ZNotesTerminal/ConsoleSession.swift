import AppKit
import SwiftTerm
import ZNotesCore

/// The SwiftTerm view; marks itself so the window routes keys to it unfiltered.
class ZConsoleView: LocalProcessTerminalView, ConsoleFocusMarker {
    /// Clipboard used by paste and by programs in the terminal (tests use a private pasteboard).
    var pasteboard = NSPasteboard.general
    /// `terminal.allowClipboardWrite`.
    var allowClipboardWrite = false
    /// `terminalDelegate` is weak in SwiftTerm: without this reference the terminal would stop responding.
    private var viewDelegate: ConsoleViewDelegate?

    override init(frame: CGRect, font: NSFont? = nil, options: TerminalOptions) {
        super.init(frame: frame, font: font, options: options)
        let delegate = ConsoleViewDelegate(view: self)
        viewDelegate = delegate
        terminalDelegate = delegate
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Sends the clipboard text without control characters. `super.paste` is not called: it reads the clipboard itself.
    override func paste(_ sender: Any) {
        insert(ConsolePaste.clean(pasteboard.string(forType: .string) ?? ""))
    }

    /// Types `text` into the program, as a bracketed paste when the program asked for that.
    private func insert(_ text: String) {
        guard !text.isEmpty else { return }
        unmarkText()
        var bytes = Array(text.utf8)
        if getTerminal().bracketedPasteMode {
            bytes = EscapeSequences.bracketedPasteStart + bytes + EscapeSequences.bracketedPasteEnd
        }
        send(data: bytes[...])
    }

    // MARK: Dropped files

    /// False once the program of the tab has ended: there is nobody to type the paths to.
    var acceptsFiles: () -> Bool = { true }
    /// A dropped path cannot be typed (see `ShellPath`); nothing of the drop was inserted.
    var onFilesRejected: (() -> Void)?
    /// See `ConsoleContext.activatesAppOnDrop`.
    var activatesAppOnDrop = true
    func activateApp() { NSApp.activate(ignoringOtherApps: true) }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { dropOperation(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { dropOperation(sender) }

    /// Types the paths of the files and folders, without ↩: the command runs when the user says so.
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard dropOperation(sender) == .copy else { return false }
        // Finder may give a reference to a file (`/.file/id=…`), and the shell needs its path.
        let paths = droppedFiles(sender).map { ($0 as NSURL).filePathURL?.path }
        guard !paths.contains(nil) else { return false }
        guard let text = ShellPath.escape(paths.compactMap { $0 }) else {
            onFilesRejected?()
            return false
        }
        // So that the next ↩ reaches the terminal, also after a drag from another program, which is still the active one.
        window?.makeFirstResponder(self)
        window?.makeKey()
        if activatesAppOnDrop { activateApp() }
        insert(text)
        return true
    }

    private func dropOperation(_ sender: NSDraggingInfo) -> NSDragOperation {
        // Asked again and again while the files hover: only whether there are any, reading thousands of them takes long.
        acceptsFiles() && sender.draggingSourceOperationMask.contains(.copy)
            && sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: Self.fileURLsOnly) ? .copy : []
    }

    private static let fileURLsOnly: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    private func droppedFiles(_ sender: NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: Self.fileURLsOnly) as? [URL] ?? []
    }

    // MARK: Links

    /// A link was ⌘-clicked; nil: it is not one to open.
    var onOpenLink: ((TerminalLink?) -> Void)?

    /// `super` is not called: it would open the link itself. What happens to a link is decided by `TerminalLink`.
    override func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        onOpenLink?(TerminalLink(link))
    }

    /// Called on the main thread when the selection appears, changes or disappears.
    var onSelectionChange: (() -> Void)?

    override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        DispatchQueue.main.async { [weak self] in self?.onSelectionChange?() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
    }

    /// Tabs in the background are not in the window and may miss an appearance change.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyThemeColors()
    }

    /// Colors of both themes; the view shows the one that matches its appearance.
    var colors = ColorSettings() { didSet { applyThemeColors() } }
    private var applied: ThemeColors?

    /// Sets text, background and the ANSI palette; output that is already on screen is redrawn in the new colors.
    func applyThemeColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let theme = dark ? colors.dark : colors.light
        guard theme != applied else { return } // keep colors a program has set (OSC 4, 10, 11) while the theme stays
        applied = theme
        nativeForegroundColor = NSColor(theme.terminalText)
        nativeBackgroundColor = NSColor(theme.terminalBackground)
        installColors(theme.terminalAnsi.map { Color(red8: UInt16($0.red), green8: UInt16($0.green), blue8: UInt16($0.blue)) })
    }
}

private extension NSColor {
    convenience init(_ c: HexColor) {
        self.init(srgbRed: CGFloat(c.red) / 255, green: CGFloat(c.green) / 255, blue: CGFloat(c.blue) / 255, alpha: 1)
    }
}

/// One console tab: a shell on a PTY, its terminal view and the facts the app needs (cwd, busy, pid).
final class ConsoleSession: NSObject, LocalProcessTerminalViewDelegate {
    let view: ZConsoleView
    private(set) var cwd: String
    private(set) var oscTitle: String?
    private(set) var shellName = "shell"
    private(set) var shellPid: Int32 = 0
    private(set) var startedAt: Double?
    var exited = false
    private var launchedAt = Date()
    /// The shell could not be started or died at once: the tab stays open and shows why.
    private(set) var failed = false

    var onExit: ((ConsoleSession) -> Void)?
    var onMetaChange: ((ConsoleSession) -> Void)?

    init(cwd: String, settings: TerminalSettings, colors: ColorSettings = ColorSettings(), font: NSFont) {
        self.cwd = cwd
        let options = TerminalOptions(scrollback: settings.scrollbackLines)
        view = ZConsoleView(frame: NSRect(x: 0, y: 0, width: 600, height: 200), font: font, options: options)
        super.init()
        view.processDelegate = self
        view.optionAsMetaKey = settings.optionAsMeta // SwiftTerm defaults to true
        view.colors = colors
        view.allowClipboardWrite = settings.allowClipboardWrite
        view.acceptsFiles = { [weak self] in self.map { !$0.exited } ?? false }
        ConsoleRegistry.shared.add(self)
    }

    var displayTitle: String { oscTitle ?? shellName }
    var isAlive: Bool { !exited && ProcessProbe.isAlive(shellPid) }

    /// The foreground process group of the PTY; equal to the shell's pid while the shell is idle.
    var foregroundPid: Int32 {
        guard !exited, view.process.childfd >= 0 else { return 0 }
        let g = tcgetpgrp(view.process.childfd)
        return g > 0 ? g : 0
    }

    var isBusy: Bool {
        let fg = foregroundPid
        return isAlive && fg > 0 && fg != shellPid
    }

    func start(settings: TerminalSettings, localeIdentifier: String, appVersion: String) {
        launchedAt = Date()
        let launch: ShellLaunch
        do {
            launch = try ShellResolver.resolve(settings: settings)
        } catch ShellError.notExecutable(let path) {
            fail(L("не удалось запустить \(path): файл не найден или не исполняемый",
                   "cannot start \(path): the file does not exist or is not executable"))
            return
        } catch {
            fail(L("не удалось запустить shell: \(error.localizedDescription)", "cannot start the shell: \(error.localizedDescription)"))
            return
        }
        shellName = (launch.executable as NSString).lastPathComponent
        let parent = ProcessInfo.processInfo.environment
        let env = ShellEnvironment.build(parent: parent, shellPath: ShellResolver.userShell(), localeIdentifier: localeIdentifier,
                                         appVersion: appVersion, overrides: settings.env)
        InheritedDescriptors.markCloseOnExec()
        SignalDispositions.withDefaultsForChild {
            view.startProcess(executable: launch.executable, args: launch.args, environment: env,
                              execName: launch.execName, currentDirectory: cwd)
        }
        guard view.process.running else {
            fail(L("не удалось запустить \(launch.executable): forkpty завершился с ошибкой",
                   "cannot start \(launch.executable): forkpty failed"))
            return
        }
        shellPid = view.process.shellPid
        startedAt = Date().timeIntervalSince1970
    }

    private func fail(_ message: String) {
        failed = true
        exited = true
        view.feed(text: "[znotes] \(message)\r\n")
        onMetaChange?(self)
    }

    func send(text: String) {
        guard !exited else { return }
        view.process.send(data: Array(text.utf8)[...])
    }

    /// Scrollback plus screen as text (rows wrapped at the terminal width stay separate lines).
    var text: String { String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self) }

    /// The last `rows` rows of `text`. Reads only those rows: converting the whole scrollback takes long enough to
    /// block the main thread noticeably.
    func text(lastRows rows: Int) -> String {
        let terminal = view.getTerminal()
        let first = terminal.buffer.totalLinesTrimmed
        // Rows are addressed from the first one ever printed; the number of rows is not public.
        var end = first + terminal.buffer.yDisp + terminal.rows
        while end > first, terminal.getScrollInvariantLine(row: end - 1) == nil { end -= 1 }
        while terminal.getScrollInvariantLine(row: end) != nil { end += 1 }
        return (max(first, end - rows)..<end)
            .compactMap { terminal.getScrollInvariantLine(row: $0)?.translateToString(trimRight: true) }
            .joined(separator: "\n")
    }

    /// Reads the shell's real current directory. Returns whether it changed.
    @discardableResult
    func refreshCwd() -> Bool {
        guard !exited, let c = ProcessProbe.cwd(shellPid), c != cwd else { return false }
        cwd = c
        return true
    }

    /// Closes one tab like a quit does: SIGHUP to the shell and its foreground group, a 0.5 s grace period off the
    /// main thread, then SIGKILL. (`LocalProcess.terminate()` alone sends SIGTERM, which interactive shells ignore, and
    /// does not close the PTY while a read is pending.)
    func close() {
        guard !exited else { return }
        onExit = nil
        onMetaChange = nil
        ConsoleRegistry.terminateAsync([self])
    }

    // MARK: LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        oscTitle = title.isEmpty ? nil : title
        refreshCwd()
        onMetaChange?(self)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        refreshCwd()
        onMetaChange?(self)
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard !exited else { return }
        exited = true
        ConsoleRegistry.shared.remove(self)
        let code = exitCode ?? 0
        if code != 0, Date().timeIntervalSince(launchedAt) < 1 {
            failed = true
            view.feed(text: "\r\n[znotes] " + L("процесс завершился с кодом \(code)", "the process exited with code \(code)") + "\r\n")
            onMetaChange?(self)
            return
        }
        onExit?(self)
    }
}
