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
    private var recent = RecentFiles()
    private(set) var windowControllers: [MainWindowController] = []
    private var closedTabs: [Document] = []
    private var watchers: [UUID: FileWatcher] = [:]
    private var pendingOpenURLs: [URL] = []
    private var didRestore = false
    private var promptingDocs = Set<UUID>()
    /// Tests replace the NSWorkspace-backed external terminal launcher.
    var externalTerminalHostOverride: ExternalTerminalHost?

    // Session journal
    private let store = SessionStore(directory: AppPaths.sessionDirectory)
    private let sessionQueue = DispatchQueue(label: "znotes.session", qos: .utility)
    private var sessionTimer: Timer?
    private var writtenVersions: [UUID: Int] = [:]
    private var sessionSuspended = false
    /// Delay between the first unsaved change and its write: bounds data loss on a crash to ~1 s.
    static let sessionWriteDelay: TimeInterval = 1.0

    var effectiveSettings: AppSettings {
        var s = settings
        if let f = fontSizeOverride { s.fontSize = f }
        return s
    }

    var hasClosedTabs: Bool { !closedTabs.isEmpty }
    private var testMode: Bool { TestHooks.isActive }

    // MARK: Lifecycle

    func applicationWillFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false])
        NSApp.mainMenu = MenuBuilder.systemMainMenu()
        AppSettings.migrate()
        AppSettings.ensureFile()
        AppSettings.addColorsSection()
        settings = AppSettings.load()
        Theme.apply(settings.theme)
        recent = RecentFiles.load(limit: settings.recentFilesLimit)
        _ = lastFontSize
        plugins = PluginHost(app: self) // before the session: tabs carry plugin state
    }

    private(set) var plugins: PluginHost?

    private var sigtermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        TestHooks.redirectPasteboard()
        restoreSession()
        didRestore = true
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
        if windowControllers.isEmpty { newWindow(nil) }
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
        let dirty = windowControllers.flatMap { $0.documents }.filter { $0.isDirty }
        if settings.askToSaveOnQuit, !dirty.isEmpty {
            let alert = NSAlert()
            let count = dirty.count
            alert.messageText = LPlural(count, ru: [
                .one: "Есть \(count) несохранённый документ. Выйти?",
                .few: "Есть \(count) несохранённых документа. Выйти?",
                .many: "Есть \(count) несохранённых документов. Выйти?",
            ], en: [
                .one: "There is \(count) unsaved document. Quit?",
                .other: "There are \(count) unsaved documents. Quit?",
            ])
            alert.informativeText = L("Они сохранены в сессии и откроются при следующем запуске.",
                                      "They are kept in the session and will reopen next time.")
            alert.addButton(withTitle: L("Выйти", "Quit"))
            alert.addButton(withTitle: L("Отмена", "Cancel"))
            if Alerts.present(id: "quitWithUnsavedDocuments", alert) != .alertFirstButtonReturn { return .terminateCancel }
        }
        if !confirmQuitWithRunningConsoleProcesses() { return .terminateCancel }
        plugins?.runtime.appWillTerminate()
        flushSession(synchronously: true)
        sessionSuspended = true // windows closing during termination must not overwrite the journal
        Console.backend?.terminateAll() // SIGHUP, then SIGKILL after a shared 0.5 s deadline
        if restarting { AppRestart.startAgainAfterExit() }
        return .terminateNow
    }

    func applicationWillResignActive(_ notification: Notification) { flushSession() }

    func applicationDidBecomeActive(_ notification: Notification) {
        for wc in windowControllers {
            for doc in wc.documents { checkDisk(doc, in: wc) }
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
                    console: ConsoleState? = nil) -> MainWindowController {
        var rect = frame
        if rect == nil, let last = keyWindowController?.window?.frame {
            rect = last.offsetBy(dx: 24, dy: -24)
        }
        if let r = rect, !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(r) }) { rect = nil }
        let wc = MainWindowController(app: self, frame: rect, bottomPanel: bottomPanel, sidePanel: sidePanel, console: console)
        windowControllers.append(wc)
        return wc
    }

    func windowClosed(_ wc: MainWindowController) {
        windowControllers.removeAll { $0 === wc }
        markSessionChanged()
    }

    @objc func newWindow(_ sender: Any?) {
        let wc = makeWindow()
        wc.addDocument(makeUntitledDocument())
        wc.showWindow(nil)
    }

    /// Reached only when no window handles it (no windows open).
    @objc func newDocument(_ sender: Any?) { newWindow(sender) }

    // MARK: Documents

    func makeUntitledDocument(text: String = "") -> Document {
        let used = Set(allDocuments.compactMap { $0.isUntitled ? $0.untitledNumber : nil })
        var n = 1
        while used.contains(n) { n += 1 }
        return Document(text: text, untitledNumber: n, encoding: settings.defaultEncoding,
                        hasBOM: false, lineEnding: settings.defaultLineEnding)
    }

    var allDocuments: [Document] { windowControllers.flatMap { $0.documents } }

    func documentClosed(_ doc: Document) {
        plugins?.runtime.documentClosed(doc)
        watchers.removeValue(forKey: doc.id)?.cancel()
        if !(doc.isEmptyUntitled) {
            closedTabs.append(doc)
            if closedTabs.count > 30 { closedTabs.removeFirst() }
        }
        markSessionChanged()
    }

    func reopenClosedTab(in wc: MainWindowController) {
        guard let doc = closedTabs.popLast() else { return }
        if let url = doc.fileURL, let (owner, i) = find(url) {
            owner.activate(i)
            owner.showWindow(nil)
            return
        }
        wc.addDocument(doc)
        watch(doc)
    }

    private func find(_ url: URL) -> (MainWindowController, Int)? {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        for wc in windowControllers {
            if let i = wc.documents.firstIndex(where: { $0.fileURL?.standardizedFileURL.resolvingSymlinksInPath().path == path }) {
                return (wc, i)
            }
        }
        return nil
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

    /// Opens files as tabs. An already open file switches to its tab.
    func open(_ urls: [URL], in target: MainWindowController?) {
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
                let doc = try readDocument(url)
                if wc == nil { wc = makeWindow() }
                guard let wc else { continue }
                if let active = wc.activeDocument, active.isEmptyUntitled { wc.replaceActive(with: doc) } else { wc.addDocument(doc) }
                wc.showWindow(nil)
                noteRecent(url)
                watch(doc)
            } catch {
                showError(L("Не удалось открыть \(url.lastPathComponent): \(error.localizedDescription)",
                            "Cannot open \(url.lastPathComponent): \(error.localizedDescription)"), in: wc)
            }
        }
    }

    func readDocument(_ url: URL, encoding: TextEncoding? = nil) throws -> Document {
        let data = try Data(contentsOf: url)
        let fp = FileFingerprint.of(url)
        let decoded = try TextCodec.decode(data, forced: encoding, defaultEncoding: settings.defaultEncoding,
                                           defaultLineEnding: settings.defaultLineEnding)
        let doc = Document(text: decoded.text, fileURL: url, encoding: decoded.encoding, hasBOM: decoded.hasBOM,
                           lineEnding: decoded.lineEnding)
        doc.mixedLineEndings = decoded.mixedLineEndings
        doc.fingerprint = fp
        return doc
    }

    /// Lazily reads a clean tab restored from the session.
    func loadFromDisk(_ doc: Document, in wc: MainWindowController?) {
        guard let url = doc.fileURL else { doc.needsLoadFromDisk = false; return }
        doc.needsLoadFromDisk = false
        do {
            let data = try Data(contentsOf: url)
            let decoded = try TextCodec.decode(data, forced: doc.encoding, defaultEncoding: settings.defaultEncoding,
                                               defaultLineEnding: settings.defaultLineEnding)
            doc.apply(decoded, initialLoad: true)
            doc.fingerprint = FileFingerprint.of(url)
            doc.isDirty = false
        } catch {
            showError(L("Не удалось прочитать \(url.path): \(error.localizedDescription)",
                        "Cannot read \(url.path): \(error.localizedDescription)"), in: wc)
        }
    }

    /// Re-reads a file from disk, optionally with a specific encoding.
    func reload(_ doc: Document, in wc: MainWindowController, encoding: TextEncoding?, confirm: Bool) {
        guard let url = doc.fileURL else { return }
        let perform = { [weak self] in
            guard let self else { return }
            do {
                let data = try Data(contentsOf: url)
                let decoded = try TextCodec.decode(data, forced: encoding, defaultEncoding: self.settings.defaultEncoding,
                                                   defaultLineEnding: self.settings.defaultLineEnding)
                doc.apply(decoded)
                doc.fingerprint = FileFingerprint.of(url)
                doc.isDirty = false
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
        if saveAs || doc.fileURL == nil {
            let panel = NSSavePanel.make()
            panel.nameFieldStringValue = doc.fileURL?.lastPathComponent ?? (doc.displayName + ".txt")
            if let dir = doc.fileURL?.deletingLastPathComponent() { panel.directoryURL = dir }
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let url = panel.url, let self else { completion?(false); return }
                let saved = self.write(doc, to: url, in: wc)
                completion?(saved)
            }
            return
        }
        let url = doc.fileURL!
        // Nothing to write: the tab is unchanged and the file on disk is the one it was read from.
        if !doc.isDirty, let known = doc.fingerprint, let current = FileFingerprint.of(url), current.sameVersion(as: known) {
            plugins?.runtime.didSave(doc)
            completion?(true)
            return
        }
        if let known = doc.fingerprint, let current = FileFingerprint.of(url), !current.sameVersion(as: known) {
            let alert = NSAlert()
            alert.messageText = L("«\(doc.displayName)» изменён на диске другой программой.",
                                  "“\(doc.displayName)” was changed on disk by another application.")
            alert.informativeText = L("Перезаписать его вашей версией?", "Overwrite it with your version?")
            alert.addButton(withTitle: L("Перезаписать", "Overwrite"))
            alert.addButton(withTitle: L("Отмена", "Cancel"))
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn, let self else { completion?(false); return }
                let saved = self.write(doc, to: url, in: wc)
                completion?(saved)
            }
            return
        }
        let saved = write(doc, to: url, in: wc)
        completion?(saved)
    }

    @discardableResult
    private func write(_ doc: Document, to url: URL, in wc: MainWindowController) -> Bool {
        let data: Data
        do {
            data = try TextCodec.encode(doc.text, encoding: doc.encoding, hasBOM: doc.hasBOM, lineEnding: doc.lineEnding)
        } catch {
            let alert = NSAlert()
            alert.messageText = L("Текст нельзя сохранить в \(doc.encoding.displayName)", "Cannot save in \(doc.encoding.displayName)")
            let place = TextCodec.firstUnencodable(in: doc.text, as: doc.encoding)?.message(for: doc.encoding) ?? ""
            alert.informativeText = place + (place.isEmpty ? "" : "\n")
                + L("В тексте есть символы, которых нет в этой кодировке. Сохранить в UTF-8?",
                    "The text contains characters this encoding cannot represent. Save as UTF-8?")
            alert.addButton(withTitle: L("Сохранить в UTF-8", "Save as UTF-8"))
            alert.addButton(withTitle: L("Отмена", "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            doc.encoding = .utf8
            doc.hasBOM = false
            return write(doc, to: url, in: wc)
        }
        do {
            try AtomicFile.write(data, to: url)
        } catch {
            showError(L("Не удалось сохранить: \(error.localizedDescription)", "Save failed: \(error.localizedDescription)"), in: wc)
            return false
        }
        let wasUntitled = doc.isUntitled
        doc.fileURL = url
        if wasUntitled { doc.untitledNumber = nil }
        doc.fingerprint = FileFingerprint.of(url)
        doc.mixedLineEndings = false
        doc.isDirty = false
        noteRecent(url)
        watch(doc)
        plugins?.runtime.didSave(doc)
        wc.refreshTabs()
        wc.refreshTitle()
        wc.scheduleStatusUpdate()
        markSessionChanged()
        if url.standardizedFileURL.path == AppPaths.settingsFile.standardizedFileURL.path { reloadSettings() }
        return true
    }

    func saveAll(in wc: MainWindowController) {
        // File-backed documents save directly; untitled ones ask for a name one by one.
        for owner in windowControllers {
            for doc in owner.documents where doc.isDirty && doc.fileURL != nil { save(doc, in: owner) }
        }
        let untitled = wc.documents.filter { $0.isDirty && $0.isUntitled }
        func next(_ rest: ArraySlice<Document>) {
            guard let doc = rest.first, let i = wc.index(of: doc) else { return }
            wc.activate(i)
            save(doc, in: wc) { _ in next(rest.dropFirst()) }
        }
        next(untitled[...])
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
        guard let url = doc.fileURL, !doc.needsLoadFromDisk, let known = doc.fingerprint,
              !promptingDocs.contains(doc.id), let window = wc.window else { return }
        guard let current = FileFingerprint.of(url) else {
            // Deleted or moved away: keep the text and mark it unsaved.
            doc.fingerprint = nil
            doc.isDirty = true
            showError(L("Файл «\(doc.displayName)» удалён или перемещён. Текст остаётся во вкладке.",
                        "“\(doc.displayName)” was deleted or moved. The text stays in the tab."), in: wc)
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
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.promptingDocs.remove(doc.id)
            if response == .alertSecondButtonReturn {
                self.reload(doc, in: wc, encoding: doc.encoding, confirm: false)
            } else {
                doc.fingerprint = current
                doc.isDirty = true
            }
        }
    }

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

    func flushSession(synchronously: Bool = false) {
        guard didRestore, !sessionSuspended else { return }
        sessionTimer?.invalidate()
        sessionTimer = nil
        let ordered = orderedWindowControllers()
        let state = SessionState(windows: ordered.map { $0.sessionState() },
                                 activeWindowIndex: keyWindowController.flatMap { k in ordered.firstIndex { $0 === k } })
        var changed: [UUID: String] = [:]
        var live = Set<UUID>()
        for doc in ordered.flatMap({ $0.documents }) where doc.isUntitled || doc.isDirty {
            live.insert(doc.id)
            if writtenVersions[doc.id] != doc.contentVersion {
                changed[doc.id] = doc.text
                writtenVersions[doc.id] = doc.contentVersion
            }
        }
        writtenVersions = writtenVersions.filter { live.contains($0.key) }
        let snapshot = SessionSnapshot(state: state, changedContents: changed, liveContentIDs: live)
        let work = { [store] in
            do {
                try store.write(snapshot)
            } catch {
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
        let loaded = store.load()
        for ws in loaded.state.windows {
            let docs = ws.tabs.compactMap { restoreDocument($0, content: loaded.contents[$0.id]) }
            guard !docs.isEmpty else { continue }
            let frame = ws.frame.flatMap { f in f.count == 4 ? NSRect(x: f[0], y: f[1], width: f[2], height: f[3]) : nil }
            let wc = makeWindow(frame: frame, bottomPanel: ws.bottomPanel, sidePanel: ws.sidePanel, console: ws.console)
            for d in docs { wc.addDocument(d, activate: false) }
            wc.activate(min(max(0, ws.activeTabIndex), docs.count - 1))
        }
        if !loaded.orphans.isEmpty {
            // Content files that the journal does not know about yet: restore them as unsaved tabs.
            let wc = windowControllers.first ?? makeWindow()
            for (id, text) in loaded.orphans.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                let doc = makeUntitledDocument(text: text)
                let restored = Document(id: id, text: text, untitledNumber: doc.untitledNumber, encoding: doc.encoding,
                                        lineEnding: doc.lineEnding, isDirty: true)
                wc.addDocument(restored, activate: false)
                writtenVersions[id] = restored.contentVersion
            }
            if wc.activeDocument == nil { wc.activate(0) }
        }
        if windowControllers.isEmpty {
            let wc = makeWindow()
            wc.addDocument(makeUntitledDocument())
        }
        let activeIndex = loaded.state.activeWindowIndex ?? (windowControllers.count - 1)
        for (i, wc) in windowControllers.enumerated() where i != activeIndex { wc.window?.orderFront(nil) }
        let active = windowControllers.indices.contains(activeIndex) ? windowControllers[activeIndex] : windowControllers.last
        active?.window?.makeKeyAndOrderFront(nil)
        for doc in allDocuments where doc.fileURL != nil { watch(doc) }
        if !loaded.orphans.isEmpty || loaded.recoveredFromCorruption { DispatchQueue.main.async { self.markSessionChanged() } }
    }

    private func restoreDocument(_ ts: TabState, content: String?) -> Document? {
        let url = ts.filePath.map { URL(fileURLWithPath: $0) }
        if let url, content == nil {
            // Clean file tab: re-read lazily from disk. Skip it if the file is gone (nothing unsaved is lost).
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let doc = Document(id: ts.id, fileURL: url, encoding: ts.encoding, hasBOM: ts.hasBOM, lineEnding: ts.lineEnding)
            doc.needsLoadFromDisk = true
            doc.indentOverride = ts.indent
            applyViewState(ts, to: doc)
            return doc
        }
        let doc = Document(id: ts.id, text: content ?? "", fileURL: url, untitledNumber: url == nil ? (ts.untitledNumber ?? 1) : nil,
                           encoding: ts.encoding, hasBOM: ts.hasBOM, lineEnding: ts.lineEnding,
                           isDirty: ts.isDirty || (url != nil))
        doc.fingerprint = ts.fingerprint
        doc.indentOverride = ts.indent
        doc.needsDiskCheckOnShow = url != nil
        applyViewState(ts, to: doc)
        writtenVersions[doc.id] = doc.contentVersion
        return doc
    }

    private func applyViewState(_ ts: TabState, to doc: Document) {
        if ts.selection.count == 2 { doc.restoredSelection = NSRange(location: ts.selection[0], length: ts.selection[1]) }
        doc.restoredScrollY = ts.scrollY
        doc.monospaced = ts.monospaced ?? true
        doc.languageOverride = ts.language.flatMap(LanguageChoice.init(token:))
        plugins?.runtime.restoreTabState(doc.id, ts.plugins)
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

    /// A tab showing settings.json without edits follows the file silently: our own write must not ask
    /// "changed on disk, reload?". A tab with edits keeps the usual question.
    private func reloadCleanSettingsTabs() {
        let path = AppPaths.settingsFile.standardizedFileURL.resolvingSymlinksInPath().path
        for wc in windowControllers {
            for doc in wc.documents where !doc.isDirty && !doc.needsLoadFromDisk
                && doc.fileURL?.standardizedFileURL.resolvingSymlinksInPath().path == path {
                // The reread replaces the whole text, which would move the cursor to the end.
                let textView = doc.editor?.textView
                let old = textView.map { ($0.string, $0.selectedRange()) }
                reload(doc, in: wc, encoding: doc.encoding, confirm: false)
                if let textView, let (text, selection) = old {
                    textView.setSelectedRange(Self.selection(selection, movedFrom: text, to: textView.string))
                }
            }
        }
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
        if let valid = validateIndentItem(item) ?? validateLanguageItem(item) { return valid }
        let s = settings
        let toggles: [Selector: Bool] = [
            #selector(toggleInvisibles(_:)): s.showInvisibles, #selector(toggleToolbar(_:)): s.showToolbar, #selector(toggleWrapLines(_:)): s.wrapLines,
            #selector(toggleLineNumbers(_:)): s.showLineNumbers, #selector(toggleCurrentLineHighlight(_:)): s.highlightCurrentLine,
            #selector(toggleBracketHighlight(_:)): s.highlightBrackets, #selector(toggleSyntaxHighlighting(_:)): s.syntaxHighlighting,
            #selector(toggleIndentWithSpaces(_:)): s.indentWithSpaces,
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
            alert.runModal()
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

    init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
        arm()
    }

    private func arm() {
        guard !cancelled else { return }
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.arm() }
            return
        }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename, .extend],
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
