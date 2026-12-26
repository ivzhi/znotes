import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The submenu "Finder" of the folder tree. What it asks of macOS is replaced: no application is started, Finder is not opened.
final class FinderMenuTests: XCTestCase {
    private var support: URL!
    private var root: String!
    private var app: AppController!
    private var wc: MainWindowController!
    private var tree: FolderTree { wc.folderTree! }
    private var finder: FinderMenu { tree.finder }
    private var done: [String] = []

    private let reveal = L("Показать в Finder", "Reveal in Finder"), openWith = L("Открыть в программе", "Open With")
    private let quickLook = L("Быстрый просмотр", "Quick Look"), share = L("Поделиться…", "Share…")
    private let looking = L("Поиск программ…", "Looking for Applications…"), other = L("Другая…", "Other…")

    override func setUpWithError() throws {
        _ = NSApplication.shared
        // "!" keeps the folder on the first page of the temporary folder, as in FolderTreeTests.
        support = FileManager.default.temporaryDirectory.appendingPathComponent("!znotes-finder-\(UUID().uuidString.prefix(8))")
        let files = support.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files.appendingPathComponent("folder"), withIntermediateDirectories: true)
        for name in ["a.txt", "b.txt"] { try Data("text".utf8).write(to: files.appendingPathComponent(name)) }
        root = files.standardizedFileURL.path
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 900, height: 500), tree: TreeState())
        EditorToolbarTests.keepAlive.append(contentsOf: [app!, wc!])
        wc.addDocument(app.makeUntitledDocument())
        wc.showWindow(nil)
        wc.toggleTree(nil)
        tree.reveal(root, expandsLast: true)
        waitUntil("the files are in the tree") { tree.testRow(path("b.txt")) != nil && !tree.model.isRevealing }
        finder.system.apps = { _ in [] }
        finder.system.reveal = { [weak self] in self?.record("reveal", $0) }
        finder.system.open = { [weak self] files, app, done in
            self?.record("open in \(app.lastPathComponent)", files)
            done(nil)
        }
        finder.onPreview = { [weak self] in self?.record("preview", $0) }
        finder.onShare = { [weak self] in self?.record("share", $0) }
    }

    override func tearDown() {
        for doc in app.allDocuments { doc.isDirty = false }
        for w in app.windowControllers {
            w.window?.makeFirstResponder(nil)
            w.window?.close()
        }
        PluginHost.shared = nil
        Document.onPluginTextChange = nil
        Document.diskLoader = nil
        Document.onPathChange = nil
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    // MARK: Helpers

    private func path(_ name: String) -> String { root + "/" + name }
    private func record(_ what: String, _ files: [URL]) { done.append(what + ": " + files.map(\.lastPathComponent).joined(separator: " ")) }

    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !condition(), Date() < end { pause(0.01) }
        XCTAssertTrue(condition(), what, line: line)
    }

    private func pause(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func select(_ names: String...) {
        tree.outline.selectRowIndexes(IndexSet(names.map { tree.testRow(path($0))! }), byExtendingSelection: false)
        finder.menuNeedsUpdate(finder.menu)
    }

    /// Without the hidden ones; those that cannot be chosen in parentheses.
    private func titles(_ menu: NSMenu) -> [String] {
        menu.items.filter { !$0.isHidden }.map { $0.isSeparatorItem ? "-" : $0.isEnabled ? $0.title : "(\($0.title))" }
    }

    private func choose(_ title: String, in menu: NSMenu? = nil, line: UInt = #line) {
        let menu = menu ?? finder.menu
        guard let i = menu.items.firstIndex(where: { $0.title == title && !$0.isHidden }) else { return XCTFail("no “\(title)”", line: line) }
        menu.performActionForItem(at: i)
    }

    private static func application(_ name: String, version: String = "1", isDefault: Bool = false) -> OpeningApp {
        OpeningApp(url: URL(fileURLWithPath: "/nowhere/\(name) \(version).app"), name: name, version: version, isDefault: isDefault)
    }

    // MARK: Tests

    func testItemsForFilesAndFolders() {
        XCTAssertEqual(tree.outline.menu!.items.suffix(2).map(\.title), ["", "Finder"])
        XCTAssertTrue(tree.outline.menu!.items.last!.submenu === finder.menu)
        let forFiles = [reveal, openWith, quickLook, share], withFolder = [reveal, quickLook, share]
        select("a.txt")
        XCTAssertEqual(titles(finder.menu), forFiles)
        select("a.txt", "b.txt")
        XCTAssertEqual(titles(finder.menu), forFiles)
        select("folder")
        XCTAssertEqual(titles(finder.menu), withFolder)
        select("folder", "a.txt")
        XCTAssertEqual(titles(finder.menu), withFolder)
        XCTAssertTrue(finder.menu.items.allSatisfy { $0.keyEquivalent.isEmpty })
    }

    func testCommandsGetTheChosenFiles() {
        select("folder", "a.txt")
        for title in [reveal, quickLook, share] { choose(title) }
        waitUntil("all three") { done.count == 3 }
        XCTAssertEqual(Set(done), ["reveal: folder a.txt", "preview: folder a.txt", "share: folder a.txt"])
        XCTAssertTrue(wc.noticeBar.text.isEmpty)
    }

    /// The rows may move or be selected anew under an open menu.
    func testFilesAreThoseOfTheMomentTheMenuWasOpened() {
        select("a.txt")
        tree.outline.selectRowIndexes([tree.testRow(path("b.txt"))!], byExtendingSelection: false)
        choose(reveal)
        waitUntil("done") { !done.isEmpty }
        XCTAssertEqual(done, ["reveal: a.txt"])
    }

    func testApplications() {
        finder.system.apps = { _ in OpeningApps.sorted([Self.application("Zed"), Self.application("Alpha"), Self.application("Main", isDefault: true)]) }
        select("a.txt", "b.txt")
        finder.menuNeedsUpdate(finder.appsMenu)
        XCTAssertEqual(titles(finder.appsMenu), ["(\(looking))", "-", other])
        waitUntil("the list") { finder.appsMenu.items.count > 3 }
        let main = L("\("Main") (по умолчанию)", "\("Main") (default)")
        XCTAssertEqual(titles(finder.appsMenu), [main, "-", "Alpha", "Zed", "-", other])
        choose("Zed", in: finder.appsMenu)
        waitUntil("opened") { !done.isEmpty }
        XCTAssertEqual(done, ["open in Zed 1.app: a.txt b.txt"])

        finder.onChooseApp = { $1(URL(fileURLWithPath: "/nowhere/Chosen.app")) }
        choose(other, in: finder.appsMenu)
        waitUntil("opened in the chosen one") { done.count == 2 }
        XCTAssertEqual(done.last, "open in Chosen.app: a.txt b.txt")
    }

    func testNoApplications() {
        select("a.txt")
        finder.menuNeedsUpdate(finder.appsMenu)
        waitUntil("the answer") { titles(finder.appsMenu).first != "(\(looking))" }
        XCTAssertEqual(titles(finder.appsMenu), ["(\(L("Нет подходящих программ", "No Suitable Applications")))", "-", other])
    }

    func testCopiesOfOneApplication() {
        let apps = OpeningApps.sorted([Self.application("X", version: "1"), Self.application("X", version: "2", isDefault: true),
                                       Self.application("X", version: "2"), Self.application("A")])
        XCTAssertEqual(apps.map(\.name), ["X (2)", "A", "X (1)"])
        XCTAssertEqual(apps.map(\.isDefault), [true, false, false])
    }

    /// Only asks macOS, nothing is opened.
    func testApplicationsOfTheSystem() {
        let apps = OpeningApps.forAll([path("a.txt"), path("b.txt")])
        XCTAssertFalse(apps.isEmpty, "TextEdit at least")
        XCTAssertFalse(apps.contains { Bundle(url: $0.url)?.bundleIdentifier == OpeningApps.ownID })
        XCTAssertFalse(apps.contains { $0.name.hasSuffix(".app") })
        XCTAssertFalse(apps.dropFirst().contains(where: \.isDefault))
        XCTAssertTrue(apps.allSatisfy { $0.icon != nil })
    }

    /// The disk is asked only when the list is opened, in the background and once.
    func testDiskThatDoesNotAnswer() {
        let release = DispatchSemaphore(value: 0), lock = NSLock()
        nonisolated(unsafe) var asked = 0
        finder.system.apps = { _ in
            lock.withLock { asked += 1 }
            release.wait()
            return [Self.application("Late")]
        }
        finder.system.isThere = { _ in release.wait(); return true }
        finder.patience = 0.2
        select("a.txt")
        pause(0.1)
        XCTAssertEqual(lock.withLock { asked }, 0, "the menu itself does not ask")
        for _ in 0..<3 {
            finder.menuNeedsUpdate(finder.appsMenu)
            pause(0.05)
        }
        XCTAssertEqual(lock.withLock { asked }, 1)
        XCTAssertEqual(titles(finder.appsMenu), ["(\(looking))", "-", other])

        choose(reveal)
        waitUntil("the reason") { wc.noticeBar.text == L("Диск не отвечает. Попробуйте ещё раз позже.", "The disk is not responding. Try again later.") }
        release.signal()
        release.signal()
        waitUntil("the list") { titles(finder.appsMenu).first == "Late" }
        pause(0.1)
        XCTAssertEqual(done, [], "too late to do it")
    }

    /// An answer about files the menu is not about any more is dropped.
    func testLateAnswerAboutOtherFiles() {
        let release = DispatchSemaphore(value: 0), a = path("a.txt")
        finder.system.apps = { paths in
            if paths == [a] { release.wait() }
            return [Self.application(paths == [a] ? "ForA" : "ForB")]
        }
        select("a.txt")
        finder.menuNeedsUpdate(finder.appsMenu)
        select("b.txt")
        finder.menuNeedsUpdate(finder.appsMenu)
        waitUntil("b") { titles(finder.appsMenu).first == "ForB" }
        release.signal()
        pause(0.2)
        XCTAssertEqual(titles(finder.appsMenu).first, "ForB")
    }

    func testReasonsAreShown() throws {
        select("a.txt", "b.txt")
        try FileManager.default.removeItem(atPath: path("a.txt"))
        choose(reveal)
        waitUntil("the rest is shown") { done == ["reveal: b.txt"] }
        XCTAssertEqual(wc.noticeBar.text, MissingFile.message(gone: ["a.txt"]))

        let error = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "It is broken."])
        finder.system.apps = { _ in [Self.application("Bad")] }
        finder.system.open = { _, _, done in done(error) }
        waitUntil("the row is gone") { tree.testRow(path("a.txt")) == nil }
        select("b.txt")
        finder.menuNeedsUpdate(finder.appsMenu)
        waitUntil("the list") { titles(finder.appsMenu).first == "Bad" }
        choose("Bad", in: finder.appsMenu)
        waitUntil("the reason") { wc.noticeBar.text == L("Не удалось открыть в программе «\("Bad")». \("It is broken.")", "Cannot open with “\("Bad")”. \("It is broken.")") }
    }
}
