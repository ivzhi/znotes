import AppKit
import ZNotesCore
import ZNotesTerminal

public enum ZNotes {
    private static var controller: AppController?

    /// Entry point used by the `znotes` executable.
    public static func run() -> Never {
        InterfaceLanguage.applyAtLaunch() // first: nothing may ask macOS for a text before
        LaunchMetrics.markProcessStart()
        TerminalModule.install()
        let app = NSApplication.shared
        let controller = AppController()
        self.controller = controller
        app.delegate = controller
        app.setActivationPolicy(.regular)
        app.run()
        exit(0)
    }
}

final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private(set) var settings = AppSettings()
    private var fontSizeOverride: Double?
    /// Font size the plugins know about.
    private lazy var lastFontSize = effectiveSettings.fontSize
    private(set) var recent = RecentFiles()
    private(set) var windowControllers: [MainWindowController] = []
    private var closed = ClosedItems()
    private var watchers: [UUID: FileWatcher] = [:]
    private var pendingOpenURLs: [URL] = []
    private var didRestore = false
    private var promptingDocs = Set<UUID>()
    /// Tabs whose question about saving is open.
    private var savingDocs = Set<UUID>()
    /// Files that vanished a moment ago: one message for all of them.
    private var vanishedFiles: [MissingFile] = []
    private var vanishedFilesTimer: DispatchWorkItem?
    /// Asks where to save a file with this name, starting in the folder and saying why. Tests answer instead of the panel.
    var chooseSavePlace: (String, URL?, String?, NSWindow, @escaping (URL?) -> Void) -> Void = { name, folder, message, window, done in
        let panel = NSSavePanel.make()
        panel.nameFieldStringValue = name
        if let folder { panel.directoryURL = folder }
        if let message { panel.message = message }
        panel.beginSheetModal(for: window) { done($0 == .OK ? panel.url : nil) }
    }
    /// Tests replace the NSWorkspace-backed external terminal launcher.
    var externalTerminalHostOverride: ExternalTerminalHost?

    // Session journal
    let store = SessionStore(directory: AppPaths.sessionDirectory, preservesLineEndings: true)
    let sessionQueue = DispatchQueue(label: "znotes.session", qos: .utility)
    private var sessionTimer: Timer?
    private var writtenVersions: [UUID: Int] = [:]
    private var sessionSuspended = false
    /// Tabs are on their way from closed windows to open ones: the last written session is right, a new one would not be.
    private var movingTabs = false
    /// Delay between the first unsaved change and its write: bounds data loss on a crash to ~1 s.
    static let sessionWriteDelay: TimeInterval = 1.0

    var effectiveSettings: AppSettings {
        var s = settings
        if let f = fontSizeOverride { s.fontSize = f }
        return s
    }

    var hasClosedTabs: Bool { !closed.isEmpty }
    private var testMode: Bool { TestHooks.isActive }

    // MARK: Lifecycle

    func applicationWillFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false])
        NSApp.mainMenu = MenuBuilder.systemMainMenu(withoutWindows: self)
        AppSettings.migrate()
        AppSettings.ensureFile()
        AppSettings.addColorsSection()
        settings = AppSettings.load()
        Theme.apply(settings.theme)
        recent = RecentFiles.load(limit: settings.recentFilesLimit)
        favorites = Favorites.load()
        _ = lastFontSize
        openFiles.onChange = { [weak self] in
            guard let self else { return }
            for wc in self.windowControllers { wc.folderTree?.setOpen(self.openFiles.files) }
        }
        openFilesObserver = NotificationCenter.default.addObserver(forName: .znOpenFilesChanged, object: nil, queue: nil) { [weak self] _ in
            self?.openFilesChanged()
        }
        plugins = PluginHost(app: self) // before the session: tabs carry plugin state
    }

    private(set) var plugins: PluginHost?

    // MARK: Open files, for the folder trees

    let openFiles = OpenFiles()
    private var openFilesObserver: NSObjectProtocol?
    private var openFilesUpdateScheduled = false

    deinit { if let openFilesObserver { NotificationCenter.default.removeObserver(openFilesObserver) } }

    /// Many tabs may open or close in a row: the trees change once.
    func openFilesChanged() {
        guard !openFilesUpdateScheduled, windowControllers.contains(where: { $0.folderTree != nil }) else { return }
        openFilesUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.openFilesUpdateScheduled = false
            self.openFiles.update(self.allDocuments.compactMap { doc in
                doc.fileURL.map { ($0.standardizedFileURL.path, doc.isDirty) }
            })
        }
    }

    private var sigtermSource: DispatchSourceSignal?

    /// From here on the session is written.
    func startSession() {
        restoreSession()
        didRestore = true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        TestHooks.redirectPasteboard()
        startSession()
        // SIGTERM (logout, shutdown, `kill`) would end the process without AppKit's terminate path.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            self?.flushSession(synchronously: true)
            Console.backend?.terminateAll()
            exit(0)
        }
        term.resume()
        sigtermSource = term
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let cli = Self.filePaths(in: Array(CommandLine.arguments.dropFirst())).map { URL(fileURLWithPath: $0, relativeTo: cwd) }
        let toOpen = pendingOpenURLs + cli
        pendingOpenURLs = []
        if !toOpen.isEmpty { open(toOpen, in: keyWindowController) }
        if !testMode { NSApp.activate() }
        LaunchMetrics.reportWhenWindowIsReady(keyWindowController?.window)
        if TestHooks.dumpPath != nil { plugins?.loadEnabledPlugins(); TestHooks.dump(self); return }
        // After the window is ready for input: restored expanded consoles start their shells, then plugins load
        // (a slow plugin does not delay the window), then the test script runs.
        DispatchQueue.main.async { [self] in
            windowControllers.forEach { $0.startRestoredConsole() }
            windowControllers.forEach { $0.startRestoredTree() }
            plugins?.loadEnabledPlugins()
            LaunchMetrics.markPluginsReady()
            TestHooks.runScript(self)
        }
    }

    /// File arguments, without Cocoa user-defaults overrides (`-Key Value`) and `-psn_…`.
    static func filePaths(in args: [String]) -> [String] {
        var files: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--" { files += args[(i + 1)...]; break }
            if a.hasPrefix("-psn_") { i += 1; continue }
            if a.hasPrefix("-") { i += 2; continue } // -Key Value
            files.append(a)
            i += 1
        }
        return files
    }

    /// The `-Key Value` pairs that `filePaths` leaves out.
    static func defaultsOverrides(in args: [String]) -> [String] {
        var pairs: [String] = []
        var i = 0
        while i < args.count, args[i] != "--" {
            if args[i].hasPrefix("-psn_") || !args[i].hasPrefix("-") { i += 1; continue }
            if i + 1 < args.count { pairs += args[i...(i + 1)] }
            i += 2
        }
        return pairs
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if didRestore { open(urls, in: keyWindowController) } else { pendingOpenURLs.append(contentsOf: urls) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if windowControllers.isEmpty, !restoreClosedWindows() { newWindow(nil) }
        return true
    }

    /// The quit in progress is a restart.
    private var restarting = false

    /// Quits with all the questions of quitting and starts again; "Cancel" in any of them keeps the app running.
    func restart() {
        settingsWindow?.window?.makeFirstResponder(nil) // a font size still being typed counts
        restarting = true
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        defer { restarting = false }
        if settings.askToSaveOnQuit, !confirmQuitWithChangedFiles() { return .terminateCancel }
        if !confirmQuitWithRunningConsoleProcesses() { return .terminateCancel }
        plugins?.runtime.appWillTerminate()
        flushSession(synchronously: true)
        sessionSuspended = true // windows closing during termination must not overwrite the journal
        Console.backend?.terminateAll() // SIGHUP, then SIGKILL after a shared 0.5 s deadline
        if restarting { AppRestart.startAgainAfterExit() }
        return .terminateNow
    }

    /// The question of closing a window, for all open ones. False: the user cancelled, or a file could not be saved.
    private func confirmQuitWithChangedFiles() -> Bool {
        let changed = allDocuments.filter(\.hasUnsavedFile)
        guard !changed.isEmpty else { return true }
        switch Alerts.present(id: "quitWithUnsavedDocuments", UnsavedFiles.question(changed)) {
        case .alertFirstButtonReturn:
            let failures = saveFiles(changed)
            guard let first = failures.first else { return true }
            if let wc = windowControllers.first(where: { $0.index(of: first.doc) != nil }), let i = wc.index(of: first.doc) {
                wc.activate(i)
                wc.showWindow(nil)
            }
            // Later: quitting is cancelled first.
            DispatchQueue.main.async {
                Alerts.present(id: "saveFailed", UnsavedFiles.report(failures, title: L("znotes не закрыт: не все файлы удалось сохранить",
                                                                                       "znotes did not quit: some files could not be saved")))
            }
            return false
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    func applicationWillResignActive(_ notification: Notification) { flushSession() }

    func applicationDidBecomeActive(_ notification: Notification) {
        for wc in windowControllers {
            for doc in wc.documents { checkDisk(doc, in: wc) }
            wc.folderTree?.refresh()
        }
    }

    // MARK: Windows

    var keyWindowController: MainWindowController? {
        // The settings panel can be key without being a document window: then the main window decides.
        for w in [NSApp.keyWindow, NSApp.mainWindow] {
            if let wc = windowControllers.first(where: { $0.window === w && w != nil }) { return wc }
        }
        return windowControllers.last
    }

    @discardableResult
    func makeWindow(frame: NSRect? = nil, bottomPanel: PanelState = PanelState(), sidePanel: PanelState = PanelState(),
                    console: ConsoleState? = nil, tree: TreeState = TreeState()) -> MainWindowController {
        var rect = frame
        if rect == nil, let last = keyWindowController?.window?.frame {
            rect = last.offsetBy(dx: 24, dy: -24)
        }
        if let r = rect, !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(r) }) { rect = nil }
        let wc = MainWindowController(app: self, frame: rect, bottomPanel: bottomPanel, sidePanel: sidePanel, console: console, tree: tree)
        windowControllers.append(wc)
        return wc
    }

    /// The window's tabs stay in the session. They change their owner in one go, before anything else runs: a session
    /// written in between would delete their texts.
    func windowClosed(_ wc: MainWindowController, state: WindowState, documents: [Document]) {
        documents.forEach { $0.keepViewState() }
        windowControllers.removeAll { $0 === wc }
        closed.add(ClosedWindow(state: state, documents: documents))
        documents.forEach(detach)
        flushSession()
    }

    /// Brings back all closed windows, the last closed one in front. False when there are none.
    @discardableResult
    func restoreClosedWindows() -> Bool {
        guard !closed.windows.isEmpty else { return false }
        // First every tab gets into a window, without a session written in between: it would miss some of them.
        movingTabs = true
        let restored = closed.takeWindows().map { window in
            let state = window.sessionState, wc = makeWindow(state)
            window.documents.forEach { wc.addDocument($0, activate: false) }
            return (wc: wc, active: state.activeTabIndex)
        }
        movingTabs = false
        for (wc, active) in restored {
            wc.documents.forEach { catchUpWithDisk($0, in: wc) }
            wc.activate(active)
            wc.showWindow(nil)
            wc.documents.forEach { askAboutDisk($0, in: wc) }
            DispatchQueue.main.async {
                wc.startRestoredConsole()
                wc.startRestoredTree()
            }
        }
        return true
    }

    private func makeWindow(_ state: WindowState) -> MainWindowController {
        let frame = state.frame.flatMap { f in f.count == 4 ? NSRect(x: f[0], y: f[1], width: f[2], height: f[3]) : nil }
        return makeWindow(frame: frame, bottomPanel: state.bottomPanel, sidePanel: state.sidePanel, console: state.console,
                          tree: state.tree ?? TreeState())
    }

    @objc func newWindow(_ sender: Any?) {
        let wc = makeWindow()
        wc.addDocument(makeUntitledDocument())
        wc.showWindow(nil)
    }

    /// Reached only when no window handles it (no windows open).
    @objc func newDocument(_ sender: Any?) {
        if windowControllers.isEmpty, restoreClosedWindows(), let wc = keyWindowController {
            wc.newDocument(sender)
        } else {
            newWindow(sender)
        }
    }

    /// ⌘⇧T without windows.
    @objc func reopenClosedTab(_ sender: Any?) {
        guard windowControllers.isEmpty, !restoreClosedWindows(), hasClosedTabs else { return }
        let wc = makeWindow()
        reopenClosedTab(in: wc)
        wc.showWindow(nil)
    }

    // MARK: Documents

    func makeUntitledDocument(text: String = "") -> Document {
        let used = Set((allDocuments + closed.windows.flatMap(\.documents)).compactMap { $0.isUntitled ? $0.untitledNumber : nil })
        var n = 1
        while used.contains(n) { n += 1 }
        return Document(text: text, untitledNumber: n, encoding: settings.defaultEncoding,
                        hasBOM: false, lineEnding: settings.defaultLineEnding)
    }

    var allDocuments: [Document] { windowControllers.flatMap { $0.documents } }

    func documentClosed(_ doc: Document) {
        doc.keepViewState()
        detach(doc)
        closed.add(doc)
        markSessionChanged()
    }

    /// A tab leaves its window: plugins and the file watcher let it go.
    private func detach(_ doc: Document) {
        plugins?.runtime.documentClosed(doc)
        watchers.removeValue(forKey: doc.id)?.cancel()
        dropNotice(about: doc)
    }

    /// Before a closed tab is shown again: without edits it follows its file.
    private func catchUpWithDisk(_ doc: Document, in wc: MainWindowController) {
        watch(doc)
        guard let url = doc.fileURL, !doc.isDirty, !doc.needsLoadFromDisk, let known = doc.fingerprint,
              let current = FileFingerprint.of(url), !current.sameVersion(as: known) else { return }
        reloadKeepingSelection(doc, in: wc)
    }

    /// Once it is on the screen: with edits, the user decides about a changed file; the text of a deleted one stays, unsaved.
    private func askAboutDisk(_ doc: Document, in wc: MainWindowController) {
        if !doc.needsDiskCheckOnShow { checkDisk(doc, in: wc) }
    }

    func reopenClosedTab(in wc: MainWindowController) {
        guard let doc = closed.popTab() else { return }
        if let url = doc.fileURL, let (owner, i) = find(url), !doc.isDirty || !owner.documents[i].isDirty {
            owner.activate(i)
            owner.showWindow(nil)
            guard doc.isDirty else { return }
            // The open tab only shows the file: the one with edits takes its place.
            watchers.removeValue(forKey: owner.documents[i].id)?.cancel()
            catchUpWithDisk(doc, in: owner)
            owner.replaceActive(with: doc)
            askAboutDisk(doc, in: owner)
            return
        }
        // Also when the file is open and both tabs have edits: neither can be dropped.
        catchUpWithDisk(doc, in: wc)
        wc.addDocument(doc)
        askAboutDisk(doc, in: wc)
    }

    private func find(_ url: URL) -> (MainWindowController, Int)? {
        for wc in windowControllers {
            if let i = wc.documents.firstIndex(where: Self.shows(url)) { return (wc, i) }
        }
        return nil
    }

    private static func shows(_ url: URL) -> (Document) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return { $0.fileURL?.standardizedFileURL.resolvingSymlinksInPath().path == path }
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if let dir = keyWindowController?.activeDocument?.fileURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        panel.begin { [weak self] response in
            guard response == .OK, let self else { return }
            self.open(panel.urls, in: self.keyWindowController)
        }
    }

    /// Larger files are opened after a question when it was only a click or a drop away.
    static var bigFileSize: Int64 = 50 << 20

    /// `open` for the folder tree and for dropped files. "Cancel" opens none of them.
    func openAskingAboutBigFiles(_ urls: [URL], in wc: MainWindowController) {
        let big = urls.compactMap { url -> (name: String, size: Int64)? in
            var st = stat()
            guard stat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, Int64(st.st_size) > Self.bigFileSize,
                  find(url.standardizedFileURL) == nil else { return nil }
            return (url.lastPathComponent, Int64(st.st_size))
        }
        guard let first = big.first, let window = wc.window else { return open(urls, in: wc) }
        func text(_ size: Int64) -> String { size.formatted(.byteCount(style: .file).locale(L10n.locale)) }
        let alert = NSAlert()
        if big.count == 1 {
            let size = text(first.size)
            alert.messageText = L("Файл «\(first.name)» большой: \(size). Открыть его?", "“\(first.name)” is a large file: \(size). Open it?")
            alert.informativeText = L("Это может занять время и много памяти.", "This may take time and a lot of memory.")
        } else {
            alert.messageText = L("Открыть большие файлы?", "Open large files?")
            alert.informativeText = big.prefix(5).map { "\($0.name): \(text($0.size))" }.joined(separator: "\n") + (big.count > 5 ? "\n…" : "")
        }
        alert.addButton(withTitle: L("Открыть", "Open"))
        alert.addButton(withTitle: L("Отмена", "Cancel"))
        Alerts.presentSheet(id: "openBigFiles", alert, for: window) { [weak self, weak wc] response in
            if response == .alertFirstButtonReturn { self?.open(urls, in: wc) }
        }
    }

    /// Reading a pipe or a device may never end.
    struct NotAFile: LocalizedError {
        var errorDescription: String? {
            L("это не обычный файл, а канал, сокет или устройство", "it is a pipe, a socket or a device, not a regular file",
              note: "after “Cannot open <name>: ”")
        }
    }

    private static func contents(of url: URL) throws -> Data {
        var st = stat()
        if stat(url.path, &st) == 0, st.st_mode & S_IFMT != S_IFREG, st.st_mode & S_IFMT != S_IFDIR { throw NotAFile() }
        return try Data(contentsOf: url)
    }

    /// Opens files as tabs. An already open file switches to its tab; a tab of a closed window comes with its edits.
    func open(_ urls: [URL], in target: MainWindowController?) {
        if windowControllers.isEmpty { restoreClosedWindows() }
        var wc = target ?? keyWindowController
        for raw in urls {
            let url = raw.standardizedFileURL
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                if !isDir.boolValue {
                    showError(L("Файл не найден: \(url.path)", "File not found: \(url.path)"), in: wc)
                }
                continue
            }
            if let (owner, i) = find(url) {
                owner.activate(i)
                owner.showWindow(nil)
                wc = owner
                continue
            }
            do {
                let returned = closed.takeFromWindow(where: Self.shows(url))
                let doc = try returned ?? readDocument(url)
                if wc == nil { wc = makeWindow() }
                guard let wc else { continue }
                catchUpWithDisk(doc, in: wc)
                if let active = wc.activeDocument, active.isEmptyUntitled { wc.replaceActive(with: doc) } else { wc.addDocument(doc) }
                wc.showWindow(nil)
                noteRecent(url)
                if returned != nil { askAboutDisk(doc, in: wc) }
            } catch {
                showError(L("Не удалось открыть \(url.lastPathComponent): \(error.localizedDescription)",
                            "Cannot open \(url.lastPathComponent): \(error.localizedDescription)"), in: wc)
            }
        }
    }

    func readDocument(_ url: URL, encoding: TextEncoding? = nil) throws -> Document {
        let data = try Self.contents(of: url)
        let fp = FileFingerprint.of(url)
        let decoded = try TextCodec.decode(data, forced: encoding, defaultEncoding: settings.defaultEncoding,
                                           defaultLineEnding: settings.defaultLineEnding, preservingLineEndings: true)
        let doc = Document(text: decoded.text, fileURL: url, encoding: decoded.encoding, hasBOM: decoded.hasBOM,
                           lineEnding: decoded.lineEnding)
        doc.fingerprint = fp
        return doc
    }

    /// Lazily reads a tab restored from the session. Text typed before the file could be read is left alone, unless the
    /// user is saving it: then it moves to a new tab, and this one shows the file. False: the file has not been read.
    @discardableResult
    func loadFromDisk(_ doc: Document, in wc: MainWindowController?, saving: Bool = false) -> Bool {
        guard let url = doc.fileURL else { doc.needsLoadFromDisk = false; return true }
        let typed = doc.isDirty && doc.hasText
        guard saving || !typed else { return false }
        do {
            let decoded = try decodedFile(at: url, for: doc)
            if typed {
                guard let wc, let i = wc.index(of: doc) else { return false }
                let kept = makeUntitledDocument(text: doc.text)
                (kept.encoding, kept.hasBOM) = (doc.encoding, doc.hasBOM)
                kept.copyLineEnding(from: doc)
                (kept.monospaced, kept.indentOverride) = (doc.monospaced, doc.indentOverride)
                // Without the name of the file nothing else tells the language.
                kept.languageOverride = doc.languageOverride ?? doc.language.map { .language($0.id) }
                kept.isDirty = true
                wc.addDocument(kept, activate: false, at: i + 1)
                wc.noticeBar.message = L("Вкладка показывает файл «\(doc.displayName)» с диска. Набранный текст — в соседней вкладке «\(kept.displayName)».",
                                         "The tab shows the file “\(doc.displayName)” from the disk. The text you typed is in the next tab, “\(kept.displayName)”.")
            }
            show(decoded, of: url, in: doc)
        } catch {
            let known = doc.loadFailed
            doc.loadFailed = true
            if !saving, FileFingerprint.of(url) == nil {
                if !known { report(MissingFile(doc, textIsInTab: false)) }
            } else if saving || !known {
                showError(L("Не удалось прочитать \(url.path): \(error.localizedDescription)",
                            "Cannot read \(url.path): \(error.localizedDescription)"), in: wc)
            }
            return false
        }
        wc?.scheduleStatusUpdate()
        markSessionChanged()
        return true
    }

    private func decodedFile(at url: URL, for doc: Document) throws -> DecodedText {
        // With edits the encoding is the one chosen for them, not the one the file had.
        try TextCodec.decode(Self.contents(of: url), forced: doc.isDirty ? nil : doc.encoding, defaultEncoding: settings.defaultEncoding,
                             defaultLineEnding: settings.defaultLineEnding, preservingLineEndings: true)
    }

    /// The first read of the file of the tab.
    private func show(_ decoded: DecodedText, of url: URL, in doc: Document) {
        doc.apply(decoded, initialLoad: true)
        doc.fingerprint = FileFingerprint.of(url)
        doc.isDirty = false
        dropNotice(about: doc)
        if doc.wasShown, let editor = doc.editor { // the empty tab was on the screen
            if editor.scrollView.window != nil { editor.restoreViewState() } else { doc.wasShown = false }
        }
    }

    /// Re-reads a file from disk, optionally with a specific encoding.
    func reload(_ doc: Document, in wc: MainWindowController, encoding: TextEncoding?, confirm: Bool) {
        guard doc.fileURL != nil else { return }
        let perform = { [weak self] in
            // The path now: the file may have been moved while the question was open.
            guard let self, let url = doc.fileURL else { return }
            do {
                let data = try Self.contents(of: url)
                let decoded = try TextCodec.decode(data, forced: encoding, defaultEncoding: self.settings.defaultEncoding,
                                                   defaultLineEnding: self.settings.defaultLineEnding, preservingLineEndings: true)
                doc.apply(decoded)
                doc.fingerprint = FileFingerprint.of(url)
                doc.isDirty = false
                self.dropNotice(about: doc)
                wc.scheduleStatusUpdate()
                self.markSessionChanged()
            } catch {
                self.showError(error.localizedDescription, in: wc)
            }
        }
        guard confirm, let window = wc.window else { perform(); return }
        let alert = NSAlert()
        alert.messageText = L("Перечитать «\(doc.displayName)» с диска?", "Reload “\(doc.displayName)” from disk?")
        alert.informativeText = L("Несохранённые изменения будут потеряны.", "Unsaved changes will be lost.")
        alert.addButton(withTitle: L("Перечитать", "Reload"))
        alert.addButton(withTitle: L("Отмена", "Cancel"))
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { perform() } }
    }

    // MARK: Saving

    func save(_ doc: Document, in wc: MainWindowController, saveAs: Bool = false, completion: ((Bool) -> Void)? = nil) {
        guard let window = wc.window else { completion?(false); return }
        // The tab does not have the text of its file. Only what was typed there may be saved, and only where no file is.
        if doc.needsLoadFromDisk, let url = doc.fileURL, !doc.isDirty || !saveAs && FileFingerprint.of(url) != nil {
            let typed = doc.isDirty && doc.hasText
            guard loadFromDisk(doc, in: wc, saving: true), !typed else { completion?(false); return }
        }
        if !saveAs { relinkReturnedFile(doc) }
        let folderIsGone = !saveAs && Self.folderIsGone(doc)
        if saveAs || doc.fileURL == nil || folderIsGone {
            let name = doc.fileURL?.lastPathComponent ?? doc.suggestedName ?? (doc.displayName + ".txt")
            let folder = folderIsGone ? nil : doc.fileURL.map { $0.deletingLastPathComponent() } ?? wc.treeFolderForSaving
            let message = folderIsGone ? L("Папки, где лежал файл, больше нет. Выберите, куда его сохранить.",
                                           "The folder of this file is gone. Choose where to save the file.") : nil
            savingDocs.insert(doc.id)
            chooseSavePlace(name, folder, message, window) { [weak self] url in
                self?.savingDocs.remove(doc.id)
                guard let url, let self else { completion?(false); return }
                let saved = self.write(doc, to: url, in: wc)
                completion?(saved)
            }
            return
        }
        let url = doc.fileURL!, current = FileFingerprint.of(url)
        if let current, doc.fingerprint?.sameVersion(as: current) != true {
            let alert = NSAlert()
            if doc.fingerprint != nil {
                alert.messageText = L("«\(doc.displayName)» изменён на диске другой программой.",
                                      "“\(doc.displayName)” was changed on disk by another application.")
            } else {
                alert.messageText = L("На диске уже есть файл «\(doc.displayName)», которого znotes не читал.",
                                      "There is already a file “\(doc.displayName)” on disk that znotes has not read.")
            }
            alert.informativeText = L("Перезаписать его вашей версией?", "Overwrite it with your version?")
            alert.addButton(withTitle: L("Перезаписать", "Overwrite"))
            alert.addButton(withTitle: L("Отмена", "Cancel"))
            savingDocs.insert(doc.id)
            Alerts.presentSheet(id: "overwrite", alert, for: window) { [weak self] response in
                self?.savingDocs.remove(doc.id)
                guard response == .alertFirstButtonReturn, let self else { completion?(false); return }
                // The tab may have got another path while the question was open. The answer was about one version of one
                // file: whatever else is at the new path is asked about again.
                guard let now = doc.fileURL, now == url || FileFingerprint.of(now)?.sameVersion(as: current) != false else {
                    self.save(doc, in: wc, completion: completion)
                    return
                }
                let saved = self.write(doc, to: now, in: wc)
                completion?(saved)
            }
            return
        }
        // Nothing to write: the tab is unchanged and the file on disk is the one it was read from.
        if !doc.isDirty, current != nil {
            plugins?.runtime.didSave(doc)
            completion?(true)
            return
        }
        let saved = write(doc, to: url, in: wc)
        completion?(saved)
    }

    /// The file cannot be created again where it was.
    private static func folderIsGone(_ doc: Document) -> Bool {
        guard let url = doc.fileURL, FileFingerprint.of(url) == nil else { return false }
        // A link is saved by creating the file it points to.
        let folder = ((try? AtomicFile.resolveSymlinks(url)) ?? url).deletingLastPathComponent()
        var isFolder: ObjCBool = false
        return !FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) || !isFolder.boolValue
    }

    @discardableResult
    func write(_ doc: Document, to url: URL, in wc: MainWindowController) -> Bool {
        guard let failure = write(doc, to: url) else { return true }
        guard case .unencodable(_, let character) = failure else {
            showError(L("Не удалось сохранить: \(failure.reason)", "Save failed: \(failure.reason)"), in: wc)
            return false
        }
        let alert = NSAlert()
        alert.messageText = L("Текст нельзя сохранить в \(doc.encoding.displayName)", "Cannot save in \(doc.encoding.displayName)")
        let place = character?.message(for: doc.encoding) ?? ""
        alert.informativeText = place + (place.isEmpty ? "" : "\n")
            + L("В тексте есть символы, которых нет в этой кодировке. Сохранить в UTF-8?",
                "The text contains characters this encoding cannot represent. Save as UTF-8?")
        alert.addButton(withTitle: L("Сохранить в UTF-8", "Save as UTF-8"))
        alert.addButton(withTitle: L("Отмена", "Cancel"))
        let isOwnFile = doc.fileURL == url
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        doc.encoding = .utf8
        doc.hasBOM = false
        return write(doc, to: isOwnFile ? doc.fileURL ?? url : url, in: wc)
    }

    /// Writes the file without questions. Nil: saved.
    private func write(_ doc: Document, to url: URL) -> SaveFailure? {
        if doc.needsLoadFromDisk, Self.shows(url)(doc), FileFingerprint.of(url) != nil { return .unknownVersion }
        let data: Data
        do {
            data = try TextCodec.encode(doc.text, encoding: doc.encoding, hasBOM: doc.hasBOM, lineEnding: doc.lineEnding,
                                        preservingLineEndings: true)
        } catch {
            return .unencodable(doc.encoding, TextCodec.firstUnencodable(in: doc.text, as: doc.encoding))
        }
        do { try AtomicFile.write(data, to: url) } catch { return .failed(error) }
        let wasUntitled = doc.isUntitled
        doc.fileURL = url
        if wasUntitled { (doc.untitledNumber, doc.suggestedName) = (nil, nil) }
        doc.fingerprint = FileFingerprint.of(url)
        doc.needsLoadFromDisk = false
        doc.isDirty = false
        dropNotice(about: doc)
        noteRecent(url)
        watch(doc)
        plugins?.runtime.didSave(doc)
        if let wc = windowControllers.first(where: { $0.index(of: doc) != nil }) {
            wc.refreshTabs()
            wc.refreshTitle()
            wc.scheduleStatusUpdate()
        }
        markSessionChanged()
        if url.standardizedFileURL.path == AppPaths.settingsFile.standardizedFileURL.path { reloadSettings() }
        return nil
    }

    /// Saves changed files before their window or the app closes. One failure does not stop the others.
    func saveFiles(_ docs: [Document]) -> [(doc: Document, failure: SaveFailure)] {
        docs.compactMap { doc in
            relinkReturnedFile(doc)
            guard let url = doc.fileURL else { return nil }
            if let current = FileFingerprint.of(url) {
                guard let known = doc.fingerprint else { return (doc, .unknownVersion) }
                guard current.sameVersion(as: known) else { return (doc, .changedOnDisk) }
            }
            return write(doc, to: url).map { (doc, $0) }
        }
    }

    func saveAll(in wc: MainWindowController) {
        // File-backed documents save directly; the ones without a place ask for it one by one.
        var homeless: [(doc: Document, owner: MainWindowController)] = []
        for owner in windowControllers {
            for doc in owner.documents where doc.isDirty && doc.fileURL != nil {
                if Self.folderIsGone(doc) { homeless.append((doc, owner)) } else { save(doc, in: owner) }
            }
        }
        homeless += wc.documents.filter { $0.isDirty && $0.isUntitled }.map { ($0, wc) }
        func next(_ rest: ArraySlice<(doc: Document, owner: MainWindowController)>) {
            guard let (doc, owner) = rest.first else { return }
            guard let i = owner.index(of: doc) else { return next(rest.dropFirst()) }
            owner.activate(i)
            save(doc, in: owner) { _ in next(rest.dropFirst()) }
        }
        next(homeless[...])
    }

    // MARK: External changes

    func watch(_ doc: Document) {
        watchers.removeValue(forKey: doc.id)?.cancel()
        guard let url = doc.fileURL else { return }
        watchers[doc.id] = FileWatcher(url: url) { [weak self, weak doc] in
            guard let self, let doc, let wc = self.windowControllers.first(where: { $0.index(of: doc) != nil }) else { return }
            self.checkDisk(doc, in: wc)
        }
    }

    /// Compares the document with its file on disk and asks what to do if the file changed.
    func checkDisk(_ doc: Document, in wc: MainWindowController, restoredSession: Bool = false) {
        if doc.vanished != nil { relinkReturnedFile(doc); return }
        if doc.needsLoadFromDisk, doc.loadFailed { loadFromDisk(doc, in: wc); return }
        if doc.needsLoadFromDisk, !doc.isDirty, let url = doc.fileURL, FileFingerprint.of(url) == nil {
            // A restored tab nobody has looked at yet.
            doc.loadFailed = true
            report(MissingFile(doc, textIsInTab: false))
            return
        }
        guard let url = doc.fileURL, !doc.needsLoadFromDisk, let known = doc.fingerprint,
              !promptingDocs.contains(doc.id), let window = wc.window else { return }
        if wc.isAskingToClose { // the window checks its files again if it stays open
            if restoredSession { doc.needsDiskCheckOnShow = true }
            return
        }
        guard let current = FileFingerprint.of(url) else {
            // Deleted or moved away: keep the text and mark it unsaved.
            doc.fileVanished()
            report(MissingFile(doc, textIsInTab: true))
            return
        }
        guard !current.sameVersion(as: known) else { return }
        if let i = wc.index(of: doc) { wc.activate(i) }
        promptingDocs.insert(doc.id)
        let alert = NSAlert()
        if restoredSession {
            alert.messageText = L("«\(doc.displayName)» изменился на диске, пока программа была закрыта.",
                                  "“\(doc.displayName)” changed on disk while znotes was closed.")
            alert.informativeText = L("Во вкладке — ваша несохранённая версия. Какую оставить?",
                                      "The tab holds your unsaved version. Which one do you want?")
            alert.addButton(withTitle: L("Мою версию", "Keep Mine", context: "choice", note: "Answers the question “Which one to keep?”"))
            alert.addButton(withTitle: L("С диска", "Use Disk Version"))
        } else {
            alert.messageText = L("«\(doc.displayName)» изменён на диске.", "“\(doc.displayName)” changed on disk.")
            alert.informativeText = doc.isDirty
                ? L("Перечитать файл? Ваши несохранённые изменения будут потеряны.", "Reload it? Your unsaved changes will be lost.")
                : L("Перечитать файл?", "Reload it?")
            alert.addButton(withTitle: L("Оставить мою версию", "Keep Mine"))
            alert.addButton(withTitle: L("Перечитать", "Reload"))
        }
        Alerts.presentSheet(id: "changedOnDisk", alert, for: window) { [weak self] response in
            guard let self else { return }
            self.promptingDocs.remove(doc.id)
            guard let url = doc.fileURL, FileFingerprint.of(url) != nil else { // deleted while the question was open
                self.checkDisk(doc, in: wc)
                return
            }
            if response == .alertSecondButtonReturn {
                self.reload(doc, in: wc, encoding: doc.encoding, confirm: false)
            } else {
                doc.fingerprint = current
                doc.isDirty = true
            }
        }
    }

    // MARK: Vanished files

    /// Files deleted together are noticed one after another: they are collected for a moment and named in one message.
    static let vanishedFilesDelay: TimeInterval = 0.5

    private func report(_ file: MissingFile) {
        vanishedFiles.append(file)
        guard vanishedFiles.count == 1 else { return }
        let timer = DispatchWorkItem { [weak self] in self?.showVanishedFiles() }
        vanishedFilesTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.vanishedFilesDelay, execute: timer)
    }

    private func showVanishedFiles() {
        let files = vanishedFiles
        vanishedFiles = []
        let gone = files.filter { file in
            guard let wc = windowControllers.first(where: { $0.documents.contains { $0.id == file.id } }),
                  let doc = wc.documents.first(where: { $0.id == file.id }),
                  let url = doc.fileURL, FileFingerprint.of(url) != nil else { return true }
            // It is back: another program was only replacing it. A new version is the usual question.
            doc.fileReturned()
            watch(doc)
            checkDisk(doc, in: wc)
            return false
        }
        markSessionChanged() // the next launch does not report them again
        guard !gone.isEmpty, let bar = keyWindowController?.noticeBar else { return }
        bar.missing = bar.missing.filter { old in !gone.contains { $0.id == old.id } } + gone
    }

    /// The file is back as it was: the tab belongs to it again. Another file at its place is left alone: ⌘S asks about it.
    private func relinkReturnedFile(_ doc: Document) {
        guard let known = doc.vanished, let url = doc.fileURL,
              let current = FileFingerprint.of(url), current.sameVersion(as: known) else { return }
        doc.fileReturned()
        watch(doc)
        dropNotice(about: doc)
    }

    /// The file is there again, or the tab is gone.
    private func dropNotice(about doc: Document) {
        vanishedFiles.removeAll { $0.id == doc.id }
        if vanishedFiles.isEmpty { vanishedFilesTimer?.cancel() } // the next file gets the whole delay
        for wc in windowControllers { wc.noticeBar.missing.removeAll { $0.id == doc.id } }
    }

    // MARK: Renamed files

    private(set) lazy var relocator = FileRelocator(app: self)

    /// The user has not answered a question about the file of this tab: the answer is about the file at its old path.
    func isAsking(about doc: Document) -> Bool {
        if promptingDocs.contains(doc.id) || savingDocs.contains(doc.id) { return true }
        guard let wc = windowControllers.first(where: { $0.index(of: doc) != nil }) else { return false }
        return wc.isAskingToClose || wc.window?.attachedSheet != nil
    }

    /// Everything znotes remembers that leads through the file or folder about to be renamed.
    func followers(of entry: RenamedEntry) -> [Follower] {
        let docs = Set((allDocuments + closed.documents).filter { $0.follows(entry) }.compactMap { $0.fileURL?.path })
        let trees = windowControllers.flatMap { $0.treeSessionState().expanded } + closed.windows.flatMap { $0.sessionState.tree?.expanded ?? [] }
        let folders = windowControllers.compactMap { $0.folderTree?.currentFolder } // not only expanded ones
        let lists = Set(recent.paths + favorites.paths + trees + folders + fileClipboard.paths).subtracting(docs)
        return docs.compactMap { Follower($0, entry) } + lists.compactMap { Follower.ofPathWithName($0, entry) }
    }

    /// The entry has its new name on the disk. Tabs, open and closed, the lists and the trees go with it in one step: no
    /// check of the disk, save or session comes in between. `paths`: old path → new path. `versions`: the file has gone to
    /// another disk, which may keep another date.
    func follow(_ entry: RenamedEntry, _ paths: [String: String], versions: (old: FileFingerprint, new: FileFingerprint)? = nil) {
        for doc in allDocuments + closed.documents where doc.follows(entry) {
            guard let new = doc.fileURL.flatMap({ paths[$0.path] }) else { continue }
            openFiles.moved(to: URL(fileURLWithPath: new).standardizedFileURL.path)
            doc.fileURL = URL(fileURLWithPath: new)
            if let versions, doc.fingerprint?.sameVersion(as: versions.old) == true { doc.fingerprint = versions.new }
            guard let wc = windowControllers.first(where: { $0.index(of: doc) != nil }) else { continue }
            watch(doc) // the old watcher goes with the check it may have put off
            wc.refreshTabs()
            wc.refreshTitle()
            wc.scheduleStatusUpdate()
        }
        followInLists(paths)
        closed.windows.forEach { $0.follow(paths) }
        for wc in windowControllers {
            wc.pendingTreeState.follow(paths)
            if !entry.changesFolder { wc.folderTree?.renamed(entry.from, to: entry.to, paths: paths) }
        }
        if entry.changesFolder { reloadTrees([FilePath.parent(entry.from), FilePath.parent(entry.to)]) }
        markSessionChanged()
    }

    /// Files came to these folders or left them.
    func reloadTrees(_ folders: Set<String>) { windowControllers.forEach { $0.folderTree?.reload(folders) } }

    private func followInLists(_ paths: [String: String]) {
        fileClipboard.follow(paths)
        if recent.follow(paths) { recent.save() }
        changeFavorites { $0.follow(paths) }
    }

    // MARK: Files moved and copied in the trees

    /// Cut or copied in a tree, to be pasted in the tree of any window. The clipboard of macOS is not touched.
    var fileClipboard = FileClipboard() {
        didSet {
            guard oldValue != fileClipboard else { return }
            windowControllers.forEach { $0.folderTree?.setCut(fileClipboard.cut) }
            refreshToolbars()
        }
    }
    /// One at a time.
    private(set) var transfer: FileTransfer? { didSet { refreshToolbars() } }

    /// "Paste" of a tree works or does not work now.
    private func refreshToolbars() { windowControllers.forEach { $0.editorToolbar.setNeedsRefresh() } }

    /// The window that asks whether to move the dropped files.
    private weak var askingToMove: MainWindowController? { didSet { refreshToolbars() } }
    /// Neither while files are on their way, nor while the question about a drop is open. A closed window asks nothing.
    var canStartTransfer: Bool { transfer == nil && !windowControllers.contains { $0 === askingToMove } }

    func paste(into folder: String, from wc: MainWindowController) {
        guard canStartTransfer, !fileClipboard.paths.isEmpty else { return }
        let files = fileClipboard
        if files.isCut { fileClipboard = FileClipboard() }
        startTransfer(files.paths, to: folder, isCopy: !files.isCut, from: wc)
    }

    /// Files dropped on a folder of a tree: one question for all of them, then the same as "Cut" and "Paste".
    func move(_ files: [String], into folder: String, from wc: MainWindowController) {
        let files = files.filter { !FileCopy.isSameFolder(FilePath.parent($0), folder) }
        guard canStartTransfer, !files.isEmpty else { return }
        askingToMove = wc
        DispatchQueue.main.async { [weak self, weak wc] in // the drag ends first
            guard let self, let window = wc?.window else { return }
            // ↩ and Esc are for the question, also when the files come from another window.
            window.makeKeyAndOrderFront(nil)
            Alerts.presentSheet(id: "moveFiles", MoveQuestion.alert(files, to: folder), for: window) { [weak self, weak wc] response in
                guard response == .alertFirstButtonReturn else { self?.askingToMove = nil; return }
                FileTransfer.afterSheet(of: wc) {
                    guard let self, let wc else { return }
                    self.askingToMove = nil
                    if self.transfer == nil { self.startTransfer(files, to: folder, isCopy: false, from: wc) }
                }
            }
        }
    }

    private func startTransfer(_ files: [String], to folder: String, isCopy: Bool, from wc: MainWindowController) {
        let transfer = FileTransfer(app: self, files: files, to: folder, isCopy: isCopy, in: wc)
        self.transfer = transfer
        transfer.start { [weak self] in self?.transfer = nil }
    }

    /// Tabs, also those of closed windows and closed ones, whose path leads to this file.
    func documents(of entry: RenamedEntry) -> [Document] {
        (allDocuments + closed.documents).filter { doc in doc.follows(entry) && doc.fileURL.flatMap { Follower($0.path, entry) } != nil }
    }

    /// Another file is about to take the place of theirs: the tabs keep their texts. A tab that has not been read yet is
    /// read first; a failure gives the reason, and then no tab is changed.
    func releaseFile(of docs: [Document]) -> Result<[Document.Attachment], RefusalReason> {
        for doc in docs where doc.needsLoadFromDisk && !(doc.isDirty && doc.hasText) {
            guard let url = doc.fileURL else { continue }
            do { show(try decodedFile(at: url, for: doc), of: url, in: doc) } catch {
                return .failure(RefusalReason(text: L("Файл открыт во вкладке, но прочитать его не удалось: \(error.localizedDescription)",
                                                      "The file is open in a tab but cannot be read: \(error.localizedDescription)")))
            }
        }
        let released = docs.compactMap { doc in
            watchers.removeValue(forKey: doc.id)?.cancel()
            dropNotice(about: doc)
            return doc.releaseFile()
        }
        showNames(of: docs)
        return .success(released)
    }

    /// The other file did not come.
    func takeBack(_ released: [Document.Attachment]) {
        for a in released {
            a.doc.takeBack(a)
            if allDocuments.contains(where: { $0 === a.doc }) { watch(a.doc) }
        }
        showNames(of: released.map(\.doc))
    }

    private func showNames(of docs: [Document]) {
        for wc in windowControllers where docs.contains(where: { wc.index(of: $0) != nil }) {
            wc.refreshTabs()
            wc.refreshTitle()
            wc.scheduleStatusUpdate()
        }
        openFilesChanged()
        markSessionChanged()
    }

    /// The renaming whose new paths the session on the disk may not have yet.
    var unwrittenMove: UUID?

    /// False: before the launch is over, and in tests of single windows.
    var writesSession: Bool { didRestore }
    /// znotes is quitting: the last session is written.
    var isSessionClosed: Bool { sessionSuspended }

    // MARK: Session journal

    func markSessionChanged() {
        guard didRestore, !sessionSuspended, sessionTimer == nil else { return }
        // Throttle, not debounce: continuous typing still reaches disk every ~1 s.
        let t = Timer(timeInterval: Self.sessionWriteDelay, repeats: false) { [weak self] _ in
            self?.sessionTimer = nil
            self?.flushSession()
        }
        RunLoop.main.add(t, forMode: .common)
        sessionTimer = t
    }

    /// `completion`: on the queue of the session; false: it could not be written.
    func flushSession(synchronously: Bool = false, completion: ((Bool) -> Void)? = nil) {
        guard didRestore, !sessionSuspended, !movingTabs else { return }
        sessionTimer?.invalidate()
        sessionTimer = nil
        let ordered = orderedWindowControllers()
        // Closed windows are ordinary ones in the file: all of them come back at the next launch.
        let closedWindows = closed.windows
        let active = keyWindowController.flatMap { k in ordered.firstIndex { $0 === k } }
        let state = SessionState(windows: closedWindows.map(\.sessionState) + ordered.map { $0.sessionState() },
                                 activeWindowIndex: active.map { $0 + closedWindows.count })
        var changed: [UUID: String] = [:]
        var live = Set<UUID>()
        for doc in closedWindows.flatMap(\.documents) + ordered.flatMap({ $0.documents }) where doc.isUntitled || doc.isDirty {
            live.insert(doc.id)
            if writtenVersions[doc.id] != doc.contentVersion {
                changed[doc.id] = doc.text
                writtenVersions[doc.id] = doc.contentVersion
            }
        }
        writtenVersions = writtenVersions.filter { live.contains($0.key) }
        let snapshot = SessionSnapshot(state: state, changedContents: changed, liveContentIDs: live)
        let move = unwrittenMove, journal = relocator.journal
        let work = { [store] in
            do {
                if let move { journal.syncRenaming(move) }
                try store.write(snapshot)
                if let move {
                    TestHooks.reached("session")
                    journal.finish(move)
                }
                completion?(true)
            } catch {
                completion?(false)
                NSLog("znotes: session write failed: \(error.localizedDescription)")
                DispatchQueue.main.async { [weak self] in
                    self?.writtenVersions.removeAll() // rewrite everything on the next attempt
                    self?.markSessionChanged()
                }
            }
        }
        if synchronously { sessionQueue.sync(execute: work) } else { sessionQueue.async(execute: work) }
    }

    /// Windows in front-to-back order is not stable across restarts; keep creation order instead.
    private func orderedWindowControllers() -> [MainWindowController] { windowControllers }

    private func restoreSession() {
        var loaded = store.load()
        // znotes was killed before the session got the new path of a renamed file.
        if let move = relocator.journal.recover() {
            loaded.state.follow(move)
            followInLists(move.paths)
            unwrittenMove = move.id
        }
        for ws in loaded.state.windows {
            let docs = ws.tabs.compactMap { restoreDocument($0, content: loaded.contents[$0.id]) }
            guard !docs.isEmpty else { continue }
            let wc = makeWindow(ws)
            for d in docs { wc.addDocument(d, activate: false) }
            wc.activate(min(max(0, ws.activeTabIndex), docs.count - 1))
        }
        if !loaded.orphans.isEmpty {
            // Content files that the journal does not know about yet: restore them as unsaved tabs.
            let wc = windowControllers.first ?? makeWindow()
            for (id, text) in loaded.orphans.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                let doc = makeUntitledDocument(text: text)
                let ending = TextCodec.detectLineEnding(text)?.0 ?? doc.lineEnding
                let restored = Document(id: id, text: text, untitledNumber: doc.untitledNumber, encoding: doc.encoding,
                                        lineEnding: ending, isDirty: true)
                wc.addDocument(restored, activate: false)
                if !loaded.unwritten.contains(id) { writtenVersions[id] = restored.contentVersion }
            }
            if wc.activeDocument == nil { wc.activate(0) }
        }
        for id in loaded.unwritten { writtenVersions[id] = nil }
        if windowControllers.isEmpty {
            let wc = makeWindow()
            wc.addDocument(makeUntitledDocument())
        }
        let activeIndex = loaded.state.activeWindowIndex ?? (windowControllers.count - 1)
        for (i, wc) in windowControllers.enumerated() where i != activeIndex { wc.window?.orderFront(nil) }
        let active = windowControllers.indices.contains(activeIndex) ? windowControllers[activeIndex] : windowControllers.last
        active?.window?.makeKeyAndOrderFront(nil)
        for doc in allDocuments where doc.fileURL != nil { watch(doc) }
        if !loaded.orphans.isEmpty || loaded.recoveredFromCorruption || unwrittenMove != nil { DispatchQueue.main.async { self.markSessionChanged() } }
    }

    private func restoreDocument(_ ts: TabState, content: String?) -> Document? {
        let url = ts.filePath.map { URL(fileURLWithPath: $0) }
        if let url, content == nil {
            // Clean file tab: re-read lazily from disk. Skip it if the file is gone (nothing unsaved is lost).
            guard FileManager.default.fileExists(atPath: url.path) else {
                report(MissingFile(id: ts.id, name: url.lastPathComponent, path: url.path, textIsInTab: false))
                return nil
            }
            let doc = Document(id: ts.id, fileURL: url, encoding: ts.encoding, hasBOM: ts.hasBOM, lineEnding: ts.lineEnding,
                               lineEndingChosen: ts.lineEndingChosen ?? false)
            doc.needsLoadFromDisk = true
            doc.indentOverride = ts.indent
            applyViewState(ts, to: doc)
            return doc
        }
        let doc = Document(id: ts.id, text: content ?? "", fileURL: url, untitledNumber: url == nil && ts.suggestedName == nil ? (ts.untitledNumber ?? 1) : nil,
                           encoding: ts.encoding, hasBOM: ts.hasBOM, lineEnding: ts.lineEnding,
                           lineEndingChosen: ts.lineEndingChosen ?? false, isDirty: ts.isDirty || (url != nil))
        if url == nil { doc.suggestedName = ts.suggestedName }
        doc.fingerprint = ts.fingerprint
        // Without a known version the text was typed while the file could not be read, or the file was gone: ⌘S asks before it
        // replaces a file. Without a text there is nothing to ask about: the tab reads its file.
        doc.needsLoadFromDisk = url != nil && ts.fingerprint == nil && doc.text.isEmpty
        doc.indentOverride = ts.indent
        doc.needsDiskCheckOnShow = url != nil
        applyViewState(ts, to: doc)
        writtenVersions[doc.id] = doc.contentVersion
        return doc
    }

    private func applyViewState(_ ts: TabState, to doc: Document) {
        if ts.selection.count == 2 { doc.restoredSelection = NSRange(location: ts.selection[0], length: ts.selection[1]) }
        doc.restoredSelectionCountsLF = ts.rawOffsets != true
        doc.restoredScrollY = ts.scrollY
        doc.restoredTop = ts.top
        doc.monospaced = ts.monospaced ?? true
        doc.languageOverride = ts.language.flatMap(LanguageChoice.init(token:))
        plugins?.runtime.restoreTabState(doc.id, ts.plugins)
    }

    // MARK: Favorite folders of the trees

    private(set) var favorites = Favorites()

    /// Adds, removes or renames; every tree shows the new list.
    func changeFavorites(_ change: (inout Favorites) -> Void) {
        var changed = favorites
        change(&changed)
        guard changed != favorites else { return }
        favorites = changed
        favorites.save()
        windowControllers.forEach { $0.folderTree?.setFavorites(favorites.paths) }
    }

    // MARK: Settings, recent, misc

    private func noteRecent(_ url: URL) {
        recent.add(url.path)
        recent.save()
    }

    /// Re-reads only the `plugins` section after the plugin manager wrote it.
    func reloadPluginSettings() {
        settings.plugins = AppSettings.load().plugins
    }

    func reloadSettings() {
        let oldPlugins = settings.plugins
        settings = AppSettings.load()
        if let rt = plugins?.runtime {
            for id in rt.instances.keys where oldPlugins?[id] != settings.plugins?[id] { rt.settingsChanged(pluginID: id) }
        }
        recent.limit = settings.recentFilesLimit
        fontSizeOverride = nil
        applyFontToAllEditors()
        windowControllers.forEach { $0.settingsDidChange() }
        windowControllers.forEach { $0.applyConsoleSettings() }
        settingsWindow?.sync()
    }

    func changeFontSize(by delta: Double) {
        fontSizeOverride = delta == 0 ? nil : FontSettings.clampedSize(effectiveSettings.fontSize + delta)
        applyFontToAllEditors()
        windowControllers.forEach { $0.settingsDidChange() }
    }

    private func applyFontToAllEditors() {
        Theme.apply(settings.theme)
        for doc in allDocuments { doc.editor?.apply(settings: effectiveSettings) }
        let size = effectiveSettings.fontSize
        if size != lastFontSize {
            lastFontSize = size
            plugins?.runtime.hostSettingChanged("host.editor_font_size")
        }
    }

    /// Changes one setting: writes only that key to settings.json (other keys stay; a file that cannot be parsed is left
    /// untouched and an alert is shown), then applies it to every editor and window. Returns false when nothing was written.
    @discardableResult
    private func updateSettings(_ key: String, _ value: Any, _ change: (inout AppSettings) -> Void) -> Bool {
        do {
            try SettingsFile.update([key], to: JSONValue(any: value))
        } catch {
            reportSettingsWriteError(error)
            return false
        }
        change(&settings)
        applyFontToAllEditors()
        windowControllers.forEach { $0.settingsDidChange() }
        settingsWindow?.sync()
        return true
    }

    /// The checkbox of a search bar: remembered for the next launch and new windows; other open bars keep theirs, as
    /// with their other checkboxes.
    func rememberSearchSpecialCharacters(_ on: Bool) {
        guard settings.searchSpecialCharacters != on else { return }
        do {
            try SettingsFile.update(["searchSpecialCharacters"], to: JSONValue(any: on))
            settings.searchSpecialCharacters = on
        } catch {
            reportSettingsWriteError(error)
        }
    }

    // MARK: Language (settings window)

    /// Takes effect at the next launch: the interface never mixes languages.
    func setLanguage(_ value: String) {
        guard updateSettings("language", value, { $0.language = value }) else {
            settingsWindow?.sync()
            return
        }
        reloadCleanSettingsTabs()
        offerRestartForLanguage()
    }

    /// Asks when the next launch would be in another language than this one.
    func offerRestartForLanguage() {
        guard InterfaceLanguage.resolve(setting: settings.language) != L10n.language else { return }
        let alert = NSAlert()
        alert.messageText = L("Перезапустить znotes, чтобы сменить язык?", "Restart znotes to change the language?")
        alert.informativeText = L("Вкладки и несохранённый текст останутся на месте.", "Your tabs and unsaved text will be kept.")
        alert.addButton(withTitle: L("Перезапустить сейчас", "Restart Now"))
        alert.addButton(withTitle: L("Позже", "Later")).keyEquivalent = "\u{1b}"
        if Alerts.present(id: "restartForLanguage", alert) == .alertFirstButtonReturn { restart() }
    }

    // MARK: Fonts (settings window)

    private(set) var settingsWindow: SettingsWindowController?

    /// "Settings…": one window for the app, created when first asked for.
    @objc func showSettings(_ sender: Any?) {
        plugins?.refreshLanguages()
        let controller = settingsWindow ?? SettingsWindowController(app: self)
        settingsWindow = controller
        controller.sync()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// settings.json as a tab, for everything the settings window does not show.
    func openSettingsFile() {
        AppSettings.ensureFile()
        open([AppPaths.settingsFile], in: keyWindowController)
        keyWindowController?.window?.makeKeyAndOrderFront(nil)
    }

    /// `name` nil: the system font.
    func setFontName(_ name: String?, monospaced: Bool) {
        updateFontSetting(monospaced ? "fontName" : "textFontName", name ?? NSNull()) {
            if monospaced { $0.fontName = name } else { $0.textFontName = name }
        }
    }

    /// A size chosen in the settings replaces the temporary one of the zoom buttons.
    func setBaseFontSize(_ size: Double) {
        let size = FontSettings.clampedSize(size)
        updateFontSetting("fontSize", size) {
            $0.fontSize = size
            fontSizeOverride = nil
        }
    }

    private func updateFontSetting(_ key: String, _ value: Any, _ change: (inout AppSettings) -> Void) {
        guard updateSettings(key, value, change) else {
            settingsWindow?.sync() // the controls go back to what is in effect
            return
        }
        windowControllers.forEach { $0.applyConsoleSettings() }
        reloadCleanSettingsTabs()
    }

    // MARK: Folder tree (settings window)

    func setShowHiddenFiles(_ on: Bool) {
        guard on != settings.showHiddenFiles else { return }
        updateTreeSetting("showHiddenFiles", on) { $0.showHiddenFiles = on }
    }

    /// A number out of the limits becomes the nearest one inside.
    func setTreePageSize(_ n: Double) {
        let size = AppSettings.pageSize(n)
        guard size != settings.treePageSize else { return }
        updateTreeSetting("treePageSize", size) { $0.treePageSize = size }
    }

    func setTreeSort(_ sort: TreeSort) {
        guard sort != settings.treeSort else { return }
        updateTreeSetting("treeSort", sort.rawValue) { $0.treeSort = sort }
    }

    func toggleTreeColumn(_ column: TreeColumn) {
        let columns = TreeColumn.allCases.filter { settings.treeColumns.contains($0) != ($0 == column) }
        updateTreeSetting("treeColumns", columns.map(\.rawValue)) { $0.treeColumns = columns }
    }

    private func updateTreeSetting(_ key: String, _ value: Any, _ change: (inout AppSettings) -> Void) {
        if updateSettings(key, value, change) { reloadCleanSettingsTabs() } else { settingsWindow?.sync() }
    }

    /// A tab showing settings.json without edits follows the file silently: our own write must not ask
    /// "changed on disk, reload?". A tab with edits keeps the usual question.
    private func reloadCleanSettingsTabs() {
        let path = AppPaths.settingsFile.standardizedFileURL.resolvingSymlinksInPath().path
        for wc in windowControllers {
            for doc in wc.documents where !doc.isDirty && !doc.needsLoadFromDisk
                && doc.fileURL?.standardizedFileURL.resolvingSymlinksInPath().path == path {
                reloadKeepingSelection(doc, in: wc)
            }
        }
    }

    /// The reread replaces the whole text, which would move the cursor to the end.
    private func reloadKeepingSelection(_ doc: Document, in wc: MainWindowController) {
        let old = doc.text, selection = doc.selection
        reload(doc, in: wc, encoding: doc.encoding, confirm: false)
        let new = Self.selection(selection, movedFrom: old, to: doc.text)
        if doc.wasShown { doc.editor?.textView.setSelectedRange(new) } else { doc.restoredSelection = new }
    }

    /// Where `selection` of the old text is in the new one: what follows the changed part moves with its text,
    /// the rest keeps its offset, inside the new length.
    private static func selection(_ selection: NSRange, movedFrom old: String, to new: String) -> NSRange {
        let a = Array(old.utf16), b = Array(new.utf16)
        let limit = min(a.count, b.count)
        var prefix = 0, suffix = 0
        while prefix < limit, a[prefix] == b[prefix] { prefix += 1 }
        while suffix < limit - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        // A position where text was only inserted is both before and after the change: the start of a
        // selection goes with the text behind it, a cursor or an end stays.
        func moved(_ x: Int, followsText: Bool) -> Int {
            x >= a.count - suffix && (followsText || x > prefix) ? x + b.count - a.count : min(x, b.count)
        }
        let start = moved(selection.location, followsText: selection.length > 0)
        let end = moved(NSMaxRange(selection), followsText: false)
        return NSRange(location: start, length: max(0, end - start))
    }

    private func toggle(_ key: String, _ path: WritableKeyPath<AppSettings, Bool>) {
        updateSettings(key, !settings[keyPath: path]) { $0[keyPath: path].toggle() }
    }

    @objc func toggleInvisibles(_ sender: Any?) { toggle("showInvisibles", \.showInvisibles) }
    @objc func toggleWrapLines(_ sender: Any?) { toggle("wrapLines", \.wrapLines) }
    @objc func toggleToolbar(_ sender: Any?) { toggle("showToolbar", \.showToolbar) }
    @objc func toggleLineNumbers(_ sender: Any?) { toggle("showLineNumbers", \.showLineNumbers) }
    @objc func toggleCurrentLineHighlight(_ sender: Any?) { toggle("highlightCurrentLine", \.highlightCurrentLine) }
    @objc func toggleBracketHighlight(_ sender: Any?) { toggle("highlightBrackets", \.highlightBrackets) }
    @objc func toggleSyntaxHighlighting(_ sender: Any?) { toggle("syntaxHighlighting", \.syntaxHighlighting) }
    @objc func toggleJSONValidation(_ sender: Any?) { toggle("validateJSON", \.validateJSON) }
    @objc func toggleAutoCompletion(_ sender: Any?) { toggle("autoComplete", \.autoComplete) }
    @objc func toggleHTMLTagClosing(_ sender: Any?) { toggle("closeHTMLTags", \.closeHTMLTags) }
    @objc func toggleIndentWithSpaces(_ sender: Any?) { toggle("indentWithSpaces", \.indentWithSpaces) }

    @objc func setTabWidth(_ sender: Any?) {
        guard let n = (sender as? NSMenuItem)?.tag, n > 0 else { return }
        updateSettings("tabWidth", n) { $0.tabWidth = n }
    }

    @objc func setTheme(_ sender: Any?) {
        guard let tag = (sender as? NSMenuItem)?.tag, AppSettings.Theme.allCases.indices.contains(tag) else { return }
        let t = AppSettings.Theme.allCases[tag]
        updateSettings("theme", t.rawValue) { $0.theme = t }
    }

    @objc func showKeyboardShortcuts(_ sender: Any?) {
        guard let wc = keyWindowController else { return }
        let text = MenuBuilder.shortcutsText(wc.menuBar.menus)
        wc.addDocument(makeUntitledDocument(text: text))
    }

    @objc func openRecent(_ sender: Any?) {
        guard let path = (sender as? NSMenuItem)?.representedObject as? String else { return }
        open([URL(fileURLWithPath: path)], in: keyWindowController)
    }

    @objc func clearRecent(_ sender: Any?) {
        recent.clear()
        recent.save()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu.identifier == MenuIDs.terminalShell || menu.identifier == MenuIDs.externalTerminal { updateTerminalMenu(menu); return }
        guard menu.identifier?.rawValue == "recent" else { return }
        menu.removeAllItems()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for path in recent.paths {
            let title = path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
            let i = NSMenuItem(title: title, action: #selector(openRecent(_:)), keyEquivalent: "")
            i.representedObject = path
            i.target = self
            menu.addItem(i)
        }
        if recent.paths.isEmpty {
            let i = NSMenuItem(title: L("Нет недавних файлов", "No Recent Files"), action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        } else {
            menu.addItem(.separator())
            let clear = NSMenuItem(title: L("Очистить список", "Clear Menu"), action: #selector(clearRecent(_:)), keyEquivalent: "")
            clear.target = self
            menu.addItem(clear)
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.identifier == MenuIDs.withoutWindows {
            // A window has these commands in its own menu. Without one they work, but not under an open question.
            guard windowControllers.isEmpty, NSApp.modalWindow == nil else { return false }
            return item.action != #selector(reopenClosedTab(_:)) || hasClosedTabs
        }
        if let valid = validateIndentItem(item) ?? validateLanguageItem(item) { return valid }
        let s = settings
        let toggles: [Selector: Bool] = [
            #selector(toggleInvisibles(_:)): s.showInvisibles, #selector(toggleToolbar(_:)): s.showToolbar, #selector(toggleWrapLines(_:)): s.wrapLines,
            #selector(toggleLineNumbers(_:)): s.showLineNumbers, #selector(toggleCurrentLineHighlight(_:)): s.highlightCurrentLine,
            #selector(toggleBracketHighlight(_:)): s.highlightBrackets, #selector(toggleSyntaxHighlighting(_:)): s.syntaxHighlighting,
            #selector(toggleIndentWithSpaces(_:)): s.indentWithSpaces,
            #selector(toggleJSONValidation(_:)): s.validateJSON,
            #selector(toggleAutoCompletion(_:)): s.autoComplete,
            #selector(toggleHTMLTagClosing(_:)): s.closeHTMLTags,
        ]
        if let action = item.action, let on = toggles[action] { item.state = on ? .on : .off; return true }
        if item.action == #selector(setTabWidth(_:)) { item.state = item.tag == s.tabWidth ? .on : .off; return true }
        if item.action == #selector(setTheme(_:)) {
            item.state = AppSettings.Theme.allCases.firstIndex(of: s.theme) == item.tag ? .on : .off
            return true
        }
        if item.action == #selector(openRecent(_:)) {
            return FileManager.default.fileExists(atPath: item.representedObject as? String ?? "")
        }
        return true
    }

    func showError(_ message: String, in wc: MainWindowController?) {
        let alert = NSAlert()
        alert.messageText = message
        alert.alertStyle = .warning
        if let window = wc?.window, window.isVisible, window.attachedSheet == nil {
            alert.beginSheetModal(for: window)
        } else if !testMode {
            Alerts.present(id: "error", alert)
        } else {
            Alerts.note(id: "error")
            NSLog("znotes: \(message)")
        }
    }
}

/// Watches a file for writes, deletion and replacement (atomic saves by other editors swap the inode).
final class FileWatcher {
    private let url: URL
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private var cancelled = false
    /// The file could not be opened: when it can be again, that is a change too.
    private var wasAway = false

    init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
        arm()
    }

    private func arm() {
        guard !cancelled else { return }
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else {
            wasAway = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.arm() }
            return
        }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename, .extend, .attrib],
                                                          queue: .main)
        s.setEventHandler { [weak self, weak s] in
            guard let self, let s else { return }
            let replaced = !s.data.intersection([.delete, .rename]).isEmpty
            self.schedule()
            if replaced {
                s.cancel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.arm() }
            }
        }
        s.setCancelHandler { close(fd) }
        s.resume()
        source = s
        if wasAway {
            wasAway = false
            schedule()
        }
    }

    private func schedule() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.onChange() }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    func cancel() {
        cancelled = true
        pending?.cancel()
        source?.cancel()
        source = nil
    }
}
