import AppKit
import QuickLookUI
import UniformTypeIdentifiers
import ZNotesCore

/// An application that opens the chosen files. The icon is made in the background and only shown afterwards.
struct OpeningApp: @unchecked Sendable {
    let url: URL
    let name: String
    var version = ""
    var isDefault = false
    var icon: NSImage?
}

/// What the submenu asks of macOS. Tests have their own: they start no application and open no Finder.
struct FinderSystem {
    /// Both ask the disk, which may not answer: only in the background.
    var isThere: @Sendable (String) -> Bool = { (try? FileManager.default.attributesOfItem(atPath: $0)) != nil }
    var apps: @Sendable ([String]) -> [OpeningApp] = OpeningApps.forAll
    var reveal: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    /// The answer comes on the main thread.
    var open: ([URL], URL, @escaping (Error?) -> Void) -> Void = { files, app, done in
        NSWorkspace.shared.open(files, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            DispatchQueue.main.async { done(error) }
        }
    }
}

/// The submenu "Finder" in the menu of the tree: what Finder does with files. The menu itself never asks the disk.
final class FinderMenu: NSObject, NSMenuDelegate {
    typealias Entry = (path: String, kind: FileEntry.Kind)

    var system = FinderSystem()
    /// The rows the menu of the tree is about.
    var entries: () -> [Entry] = { [] }
    var onPreview: (([URL]) -> Void)?
    var onShare: (([URL]) -> Void)?
    /// Asks for an application for the files; the answer is where it lies.
    var onChooseApp: (([String], @escaping (URL) -> Void) -> Void)?
    /// Why something was not done.
    var onProblem: ((String) -> Void)?
    /// A disk that is silent for longer is not waited for: what was asked would be done when nobody expects it.
    var patience: TimeInterval = 5

    let menu = NSMenu()
    let appsMenu = NSMenu()
    private let revealItem: NSMenuItem, openWithItem: NSMenuItem, previewItem: NSMenuItem, shareItem: NSMenuItem
    /// Concurrent: one dead disk does not hold the others.
    private let queue = DispatchQueue(label: "znotes.finder-menu", qos: .userInitiated, attributes: .concurrent)
    /// The rows when the menu was opened: they may move under it.
    private var chosen: [Entry] = []
    /// The files whose applications are being looked for: a second thread does not wait for the same disk.
    private var asked = Set<[String]>()
    /// The files the list of applications is about.
    private var listed: [String] = []

    override init() {
        revealItem = NSMenuItem(title: L("Показать в Finder", "Reveal in Finder"), action: #selector(reveal(_:)), keyEquivalent: "")
        openWithItem = NSMenuItem(title: L("Открыть в программе", "Open With", note: "submenu with a list of applications"), action: nil, keyEquivalent: "")
        previewItem = NSMenuItem(title: L("Быстрый просмотр", "Quick Look", note: "the feature of macOS"), action: #selector(preview(_:)), keyEquivalent: "")
        shareItem = NSMenuItem(title: L("Поделиться…", "Share…", note: "AirDrop, Mail, Messages"), action: #selector(share(_:)), keyEquivalent: "")
        super.init()
        for item in [revealItem, openWithItem, previewItem, shareItem] {
            if item.action != nil { item.target = self }
            menu.addItem(item)
        }
        openWithItem.submenu = appsMenu
        for m in [menu, appsMenu] {
            m.autoenablesItems = false
            m.delegate = self
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === appsMenu { return listApps() }
        chosen = entries()
        [revealItem, shareItem].forEach { $0.isEnabled = !chosen.isEmpty }
        // A pipe would be read without an end.
        previewItem.isEnabled = !chosen.isEmpty && chosen.allSatisfy { $0.kind != .other }
        openWithItem.isHidden = chosen.isEmpty || chosen.contains { $0.kind != .file }
    }

    // MARK: Applications

    private func listApps() {
        listed = openWithItem.isHidden ? [] : chosen.map(\.path)
        fill(nil)
        let paths = listed
        guard !paths.isEmpty, asked.insert(paths).inserted else { return }
        queue.async { [apps = system.apps, weak self] in
            let found = apps(paths)
            DispatchQueue.main.async {
                guard let self else { return }
                self.asked.remove(paths)
                // Meanwhile the menu may be about other files.
                if self.listed == paths { self.fill(found) }
            }
        }
    }

    /// Nil: they are still being looked for.
    private func fill(_ apps: [OpeningApp]?) {
        appsMenu.removeAllItems()
        func note(_ text: String) { appsMenu.addItem(withTitle: text, action: nil, keyEquivalent: "").isEnabled = false }
        let paths = listed
        if let apps {
            if apps.isEmpty { note(L("Нет подходящих программ", "No Suitable Applications")) }
            for app in apps {
                let title = app.isDefault ? L("\(app.name) (по умолчанию)", "\(app.name) (default)") : app.name
                let item = ClosureMenuItem(title: title) { [weak self] in self?.open(paths, with: app.url, name: app.name) }
                item.image = app.icon
                appsMenu.addItem(item)
                if app.isDefault, apps.count > 1 { appsMenu.addItem(.separator()) }
            }
        } else { note(L("Поиск программ…", "Looking for Applications…")) }
        appsMenu.addItem(.separator())
        appsMenu.addItem(ClosureMenuItem(title: L("Другая…", "Other…", note: "opens a panel to choose another application")) { [weak self] in
            self?.onChooseApp?(paths) { self?.open(paths, with: $0, name: OpeningApps.name($0)) }
        })
    }

    private func open(_ paths: [String], with app: URL, name: String) {
        whenThere(paths) { [weak self] files in
            self?.system.open(files, app) { error in
                guard let error else { return }
                self?.onProblem?(L("Не удалось открыть в программе «\(name)». \(error.localizedDescription)", "Cannot open with “\(name)”. \(error.localizedDescription)"))
            }
        }
    }

    // MARK: Commands

    @objc private func reveal(_ sender: Any?) { whenThere(chosen.map(\.path)) { [weak self] in self?.system.reveal($0) } }
    @objc private func preview(_ sender: Any?) { whenThere(chosen.map(\.path)) { [weak self] in self?.onPreview?($0) } }
    @objc private func share(_ sender: Any?) { whenThere(chosen.map(\.path)) { [weak self] in self?.onShare?($0) } }

    /// Those of the files that are still on the disk; the others are named in a message.
    private func whenThere(_ paths: [String], _ body: @escaping ([URL]) -> Void) {
        guard !paths.isEmpty else { return }
        var isWaiting = true
        queue.async { [isThere = system.isThere, weak self] in
            let there = paths.map(isThere)
            DispatchQueue.main.async {
                guard isWaiting else { return }
                isWaiting = false
                let found = zip(paths, there).filter(\.1).map(\.0), gone = zip(paths, there).filter { !$0.1 }.map(\.0)
                if !gone.isEmpty { self?.onProblem?(MissingFile.message(gone: gone.map(FilePath.name))) }
                if !found.isEmpty { body(found.map { URL(fileURLWithPath: $0) }) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + patience) { [weak self] in
            guard isWaiting else { return }
            isWaiting = false
            self?.onProblem?(L("Диск не отвечает. Попробуйте ещё раз позже.", "The disk is not responding. Try again later."))
        }
    }
}

/// The applications macOS offers for files.
enum OpeningApps {
    static let ownID = "com.ivzhi.znotes"

    /// Those that open every one of the files: the default one first, the others by name. Asks the disk.
    static let forAll: @Sendable ([String]) -> [OpeningApp] = { paths in
        var common: [URL]?, defaults = Set<URL?>(), seen = Set<String>()
        for path in paths {
            // The applications depend on the type, and in a big selection there are few of them.
            let type = (path as NSString).pathExtension.lowercased()
            if !type.isEmpty, !seen.insert(type).inserted { continue }
            let file = URL(fileURLWithPath: path)
            let apps = NSWorkspace.shared.urlsForApplications(toOpen: file)
            defaults.insert(NSWorkspace.shared.urlForApplication(toOpen: file))
            common = common.map { $0.filter(Set(apps).contains) } ?? apps
            if common?.isEmpty == true { return [] }
        }
        let main = defaults.count == 1 ? defaults.first ?? nil : nil
        let found = (common ?? []).compactMap { url -> OpeningApp? in
            let bundle = Bundle(url: url)
            // For znotes there is "Open".
            guard bundle?.bundleIdentifier != ownID, url.standardizedFileURL != Bundle.main.bundleURL.standardizedFileURL else { return nil }
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 16, height: 16)
            return OpeningApp(url: url, name: name(url), version: bundle?.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
                              isDefault: url == main, icon: icon)
        }
        return sorted(found)
    }

    static func name(_ app: URL) -> String {
        let name = FileManager.default.displayName(atPath: app.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    /// Several copies of one application are told apart by the version; the same one is there once.
    static func sorted(_ apps: [OpeningApp]) -> [OpeningApp] {
        var seen = Set<[String]>()
        // The default copy is the one that stays.
        let unique = (apps.filter(\.isDefault) + apps.filter { !$0.isDefault }).filter { seen.insert([$0.name, $0.version]).inserted }
        let count = Dictionary(grouping: unique, by: \.name).mapValues(\.count)
        return unique.map { app in
            guard count[app.name]! > 1, !app.version.isEmpty else { return app }
            return OpeningApp(url: app.url, name: "\(app.name) (\(app.version))", version: app.version, isDefault: app.isDefault, icon: app.icon)
        }.sorted {
            $0.isDefault != $1.isDefault ? $0.isDefault : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

/// The files in the Quick Look panel. The panel asks the view with the focus, so the tree gets the focus first and has
/// it again when the panel is closed.
final class TreePreview: NSObject, QLPreviewPanelDataSource {
    private var files: [URL] = []

    func show(_ files: [URL], from outline: NSOutlineView) {
        guard let window = outline.window, let panel = QLPreviewPanel.shared() else { return }
        self.files = files
        window.makeFirstResponder(outline)
        if panel.isVisible, panel.dataSource === self {
            panel.reloadData()
            panel.currentPreviewItemIndex = 0
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func begin(_ panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.currentPreviewItemIndex = 0
    }

    func end(_ panel: QLPreviewPanel) {
        if panel.dataSource === self { panel.dataSource = nil }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { files.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { files[index] as NSURL }
}

extension FolderTree {
    func setUpFinderMenu() {
        finder.onPreview = { [weak self] in if let self { self.outline.preview.show($0, from: self.outline) } }
        finder.onShare = { [weak self] in self?.share($0) }
        finder.onChooseApp = { [weak self] in self?.chooseApp(for: $0, then: $1) }
    }

    /// The list of macOS, next to the row.
    private func share(_ files: [URL]) {
        guard outline.window != nil else { return }
        let row = (0..<outline.numberOfRows).first { node(at: $0)?.entry?.path == files[0].path }
        let visible = outline.visibleRect
        let place = row.map { outline.rect(ofRow: $0).intersection(visible) } ?? .zero
        NSSharingServicePicker(items: files).show(relativeTo: place.isEmpty ? visible : place, of: outline, preferredEdge: .maxX)
    }

    private func chooseApp(for paths: [String], then: @escaping (URL) -> Void) {
        guard let window = outline.window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask).first
        panel.message = paths.count == 1
            ? L("Выберите программу, чтобы открыть «\(FilePath.name(paths[0]))»", "Choose an application to open “\(FilePath.name(paths[0]))”")
            : L("Выберите программу для выделенных файлов", "Choose an application for the selected files")
        panel.prompt = L("Открыть", "Open")
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let app = panel.url { then(app) }
        }
    }
}
