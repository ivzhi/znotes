import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The folder tree takes the whole height under the button bar; the tabs are next to it, over the editor.
final class MainAreaLayoutTests: XCTestCase {
    private var support: URL!
    private var app: AppController!
    private var wc: MainWindowController!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-area-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        wc = window()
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

    private func window(tree: TreeState = TreeState()) -> MainWindowController {
        let w = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 900, height: 500), tree: tree)
        EditorToolbarTests.keepAlive.append(contentsOf: [app!, w])
        w.addDocument(app.makeUntitledDocument())
        w.showWindow(nil)
        w.rootView.layoutSubtreeIfNeeded()
        return w
    }

    /// The place in the window, from its top left corner.
    private func place(_ view: NSView, in w: MainWindowController? = nil) -> NSRect { view.convert(view.bounds, to: (w ?? wc).rootView) }

    /// `tree`: width of the tree, 0 when it is not on the screen; `top`: the lower edge of the bars over it.
    private func check(tree: CGFloat, top: CGFloat = InWindowMenuBar.height + EditorToolbarView.height, buttons: CGFloat = 0,
                       in window: MainWindowController? = nil, _ what: String, line: UInt = #line) {
        let w = window ?? wc!, width = w.rootView.bounds.width
        let bottom = w.rootView.bounds.height - StatusBarView.height
        let left = tree > 0 ? tree + w.treeSplit.dividerThickness : 0
        XCTAssertEqual(w.treeSplit.isPanelShown, tree > 0, what, line: line)
        XCTAssertEqual(place(w.treeSplit, in: w), NSRect(x: 0, y: top, width: width, height: bottom - top), "\(what): the divider", line: line)
        if tree > 0 {
            XCTAssertEqual(place(w.treeSplit.panel, in: w), NSRect(x: 0, y: top, width: tree, height: bottom - top), "\(what): the tree", line: line)
        }
        XCTAssertEqual(place(w.tabBar, in: w), NSRect(x: left, y: top, width: width - left, height: TabBarView.height), "\(what): the tabs", line: line)
        XCTAssertEqual(w.pluginToolbar.isHidden, buttons == 0, what, line: line)
        let under = top + TabBarView.height
        if buttons > 0 {
            XCTAssertEqual(place(w.pluginToolbar, in: w), NSRect(x: left, y: under, width: width - left, height: buttons), "\(what): the buttons", line: line)
        }
        XCTAssertEqual(place(w.bottomSplit, in: w), NSRect(x: left, y: under + buttons, width: width - left, height: bottom - under - buttons),
                       "\(what): the editor and its panels", line: line)
    }

    /// Presses the view found at the point. Not `sendEvent`: a window that is not active keeps the first click to itself.
    private func press(_ x: CGFloat, _ y: CGFloat, clicks: Int = 1, dragTo end: CGFloat? = nil,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let window = wc.window!
        func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: wc.rootView.convert(NSPoint(x: x, y: y), to: nil), modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
        }
        let down = try event(.leftMouseDown, x)
        // A tab takes these from the queue.
        if let end { NSApp.postEvent(try event(.leftMouseDragged, end), atStart: false) }
        let up = try event(.leftMouseUp, end ?? x)
        NSApp.postEvent(up, atStart: false)
        let view = try XCTUnwrap(hit(x, y))
        withDragDeadline(releaseAt: up.locationInWindow, in: window, file: file, line: line) { view.mouseDown(with: down) }
        while NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: nil, inMode: .default, dequeue: true) != nil {}
        wc.rootView.layoutSubtreeIfNeeded()
    }

    private func hit(_ x: CGFloat, _ y: CGFloat) -> NSView? {
        wc.rootView.hitTest(wc.rootView.convert(NSPoint(x: x, y: y), to: wc.rootView.superview))
    }

    // MARK: Tests

    /// Checked without a layout pass in between: the places are right at once, the text does not jump.
    func testTabsAreNextToTheOpenTree() {
        check(tree: 0, "closed")
        wc.toggleTree(nil)
        check(tree: 220, "open")
        wc.treeSplit.setPosition(300, ofDividerAt: 0)
        check(tree: 300, "wider")
        wc.toggleTree(nil)
        check(tree: 0, "closed again")
        wc.toggleTree(nil)
        check(tree: 300, "with its width")
    }

    func testTitleOfTheTreeEndsWhereTheTabsDo() {
        wc.toggleTree(nil)
        wc.rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(place(wc.folderTree!.view).minY + TreePanelView.headerHeight, place(wc.tabBar).maxY)
    }

    func testWithoutTheButtonBar() {
        wc.toggleTree(nil)
        app.toggleToolbar(nil)
        wc.rootView.layoutSubtreeIfNeeded()
        check(tree: 220, top: InWindowMenuBar.height, "hidden bar")
        wc.toggleTree(nil)
        check(tree: 0, top: InWindowMenuBar.height, "hidden bar, closed tree")
    }

    func testButtonsOfPluginsAreUnderTheTabs() {
        wc.toggleTree(nil)
        wc.mainArea.pluginToolbarHeight = PluginToolbarView.height
        wc.rootView.layoutSubtreeIfNeeded()
        check(tree: 220, buttons: PluginToolbarView.height, "open")
        wc.toggleTree(nil)
        check(tree: 0, buttons: PluginToolbarView.height, "closed")
        wc.mainArea.pluginToolbarHeight = 0
        wc.rootView.layoutSubtreeIfNeeded()
        check(tree: 0, "no buttons")
    }

    /// The tree is open but gives way to the plugin panel: the tabs take the whole width until it is back.
    func testNarrowWindow() {
        func resize(_ width: CGFloat) {
            wc.window!.setFrame(NSRect(x: 100, y: 100, width: width, height: 500), display: true)
            wc.rootView.layoutSubtreeIfNeeded()
        }
        wc.toggleTree(nil)
        wc.isTreeOpenedLast = false
        wc.arrangePanels(plugin: PanelState(collapsed: false, size: 200))
        check(tree: 220, "wide")
        resize(420)
        XCTAssertFalse(wc.treeSplit.state.collapsed)
        check(tree: 0, "narrow")
        resize(900)
        check(tree: 220, "wide again")
    }

    func testRestoredWindowWithTheTreeOpen() {
        let w = window(tree: TreeState(collapsed: false, width: 260))
        check(tree: 260, in: w, "restored")
    }

    /// The mouse finds the tabs in their new place.
    func testMouseOnTheTabs() throws {
        wc.addDocument(app.makeUntitledDocument())
        wc.addDocument(app.makeUntitledDocument())
        wc.toggleTree(nil)
        wc.rootView.layoutSubtreeIfNeeded()
        let docs = wc.documents.map(\.id)
        func tab(_ index: Int) throws -> TabItemView {
            try XCTUnwrap(wc.tabBar.subviews.compactMap { $0 as? TabItemView }.first { $0.index == index })
        }
        let first = place(try tab(0)), last = place(try tab(2)), y = first.midY
        XCTAssertGreaterThan(first.minX, 220)
        try press(first.midX, y)
        XCTAssertEqual(wc.activeIndex, 0, "selected")
        try press(first.midX, y, dragTo: last.midX)
        XCTAssertEqual(wc.documents.map(\.id), [docs[1], docs[2], docs[0]], "moved to the end")
        XCTAssertEqual(wc.activeIndex, 2)

        let button = try tab(2).closeButton, cross = place(button)
        XCTAssertTrue(hit(cross.midX, cross.midY) === button)
        button.performClick(nil)
        XCTAssertEqual(wc.documents.map(\.id), [docs[1], docs[2]], "closed")

        try press(place(wc.tabBar).maxX - 40, y, clicks: 2)
        XCTAssertEqual(wc.documents.count, 3, "a double click beside the tabs makes a new one")
    }

    /// A dot in the name makes the first shift of tabs slow, see TabBarView.swift.
    func testNameOfTabViewHasNoDot() {
        let animator = NSStringFromClass(object_getClass(TabItemView(frame: .zero).animator())!)
        XCTAssertFalse(animator.contains("."), animator)
    }

    func testFilesCanBeDroppedOnTheTabs() throws {
        wc.toggleTree(nil)
        wc.rootView.layoutSubtreeIfNeeded()
        let bar = place(wc.tabBar)
        let target = try XCTUnwrap(hit(bar.maxX - 40, bar.midY))
        XCTAssertTrue(target === wc.tabBar)
        XCTAssertTrue(target.registeredDraggedTypes.contains(.fileURL))
    }
}
