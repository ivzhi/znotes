import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// A plugin's panel in place of the text in a real window, its text in the status bar, commands for any tab in the menu.
final class CoverPanelTests: XCTestCase {
    private static var keepAlive: [Any] = []
    private static let cover = build("FIX_COVER"), panels = build("FIX_PANELS")

    private static func build(_ variant: String) -> URL {
        let pkg = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let lib = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-cover-fixture-\(UUID().uuidString).dylib")
        removeAtExit(lib)
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        cc.arguments = ["clang", "-dynamiclib", "-O1", "-D\(variant)",
                        "-I", pkg.appendingPathComponent("Sources/ZNotesPluginABI/include").path,
                        pkg.appendingPathComponent("Tests/Fixtures/ZNTestPluginC/fixture.c").path, "-o", lib.path]
        try! cc.run()
        cc.waitUntilExit()
        return lib
    }

    /// Takes keys, as the table of a plugin does.
    private final class KeyView: NSView {
        var keys = 0
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) { keys += 1 }
    }

    private let id = "dev.znotes.cover", side = "dev.znotes.side"
    private var support: URL!
    private var app: AppController!
    private var wc: MainWindowController!
    private var runtime: PluginRuntime { app.plugins!.runtime }
    private var doc: Document { wc.activeDocument! }
    private var tv: ZTextView { doc.editor!.textView }
    private var focus: NSResponder? { wc.window?.firstResponder }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-cover-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        Self.keepAlive.append(app!)
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        try install(id, Self.cover, activation: "{\"extensions\": [\"csv\"]}")
        try install(side, Self.panels, activation: "\"global\"")
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 1000, height: 500))
        Self.keepAlive.append(wc!)
        wc.addDocument(app.makeUntitledDocument(text: "a,b\n1,2\n3,4"))
        wc.showWindow(nil)
        layout()
    }

    private func install(_ id: String, _ library: URL, activation: String) throws {
        let src = support.appendingPathComponent("src-\(id)")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: library, to: src.appendingPathComponent("libfixture.dylib"))
        try """
        {"id": "\(id)", "name": "\(id)", "version": "1.0.0", "api_version": 1, "library": "libfixture.dylib", "activation": \(activation)}
        """.write(to: src.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        try runtime.store.install(try runtime.store.inspect(src), stripQuarantine: true)
        try runtime.enable(id)
    }

    override func tearDownWithError() throws {
        for id in [id, side] { runtime.disable(id) }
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
    }

    private func layout() {
        wc.rootView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
    }

    /// For what the app does later on the main queue: on a busy machine that is later than one `layout()`.
    private func wait(_ message: String, line: UInt = #line, until isDone: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        repeat { layout() } while !isDone() && Date() < deadline
        XCTAssertTrue(isDone(), message, line: line)
    }

    private func run(_ command: String, plugin: String? = nil) {
        XCTAssertEqual(runtime.runCommand(pluginID: plugin ?? id, commandID: command, doc: doc), ZnStatus(ZN_OK), command)
        layout()
    }

    private func assertCovered(_ covered: Bool, _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(wc.cover != nil, covered, message, line: line)
        XCTAssertEqual(doc.editor?.scrollView.isHidden, covered, message, line: line)
        XCTAssertEqual(runtime.visiblePanel(for: doc, cover: true) != nil, covered, message, line: line)
        guard covered, let cover = wc.cover else { return }
        XCTAssertTrue(cover.superview === wc.editorHost, message, line: line)
        XCTAssertEqual(cover.frame, doc.editor!.scrollView.frame, message, line: line)
        XCTAssertGreaterThan(cover.frame.height, 100, message, line: line)
    }

    /// A key as the window gets it.
    private func press(_ key: String) {
        let w = wc.window!
        w.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                     context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!)
    }

    // MARK: Cover

    func testTheCoverStandsInPlaceOfTheTextAndNextToASidePanel() throws {
        assertCovered(false)
        run("cover")
        assertCovered(true)
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(wc.cover!.frame, wc.editorHost.bounds)
        run("panel-side-right", plugin: side)
        assertCovered(true, "a side panel of another plugin")
        XCTAssertEqual(wc.shownPanel?.pluginID, side)
        let split = wc.sideSplit
        split.setPosition(split.bounds.width - 301, ofDividerAt: 0)
        layout()
        XCTAssertEqual(split.panel.frame.width, 300, accuracy: 1)
        assertCovered(true, "the divider moved")
        XCTAssertEqual(wc.cover!.frame.width, split.bounds.width - 301, accuracy: 1)
        wc.window!.setFrame(NSRect(x: 100, y: 100, width: 800, height: 420), display: true)
        layout()
        assertCovered(true, "a smaller window")
        run("panel-hide", plugin: side)
        assertCovered(true)
        run("cover-hide")
        assertCovered(false)
        XCTAssertTrue(focus === tv)
        XCTAssertFalse(doc.isDirty)
    }

    func testEveryTabHasItsOwn() throws {
        run("cover")
        let first = wc.cover
        wc.addDocument(app.makeUntitledDocument(text: "second"))
        layout()
        assertCovered(false)
        XCTAssertTrue(focus === tv)
        wc.activate(0)
        layout()
        assertCovered(true)
        XCTAssertTrue(wc.cover === first)
        XCTAssertTrue(focus === first)
        run("cover-hide")
        wc.activate(1)
        layout()
        run("cover") // attaches here
        wc.removeTab(at: 1)
        layout()
        assertCovered(false)
        XCTAssertTrue(focus === tv)
    }

    func testFocusGoesToThePanelAndBack() throws {
        run("cover")
        let cover = try XCTUnwrap(wc.cover), text = doc.text
        XCTAssertTrue(focus === cover, "an empty panel keeps the keys from the text")
        press("x")
        XCTAssertEqual(doc.text, text)
        // The plugin fills it: a button, then a view that takes keys, deep inside.
        let box = NSView(frame: cover.bounds), keys = KeyView(frame: cover.bounds)
        cover.addSubview(box)
        box.addSubview(NSTextField(labelWithString: "label"))
        box.addSubview(keys)
        wait("the view inside has the focus") { focus === keys }
        press("x")
        XCTAssertEqual(keys.keys, 1)
        XCTAssertEqual(doc.text, text)
        XCTAssertTrue(app.plugins!.mayTakeKeys(id, in: wc), "the plugin's own shortcuts work in its panel")
        XCTAssertFalse(app.plugins!.mayTakeKeys(side, in: wc))
        // What gives the focus to the text gives it to the panel.
        wc.window!.makeFirstResponder(nil)
        wc.focusText()
        XCTAssertTrue(focus === keys)
        run("cover-hide")
        XCTAssertTrue(focus === tv)
        run("cover")
        XCTAssertTrue(focus === keys)
    }

    func testUndoRedoAndSaveWorkUnderTheCover() throws {
        let file = support.appendingPathComponent("a.txt")
        try "a,b".write(to: file, atomically: true, encoding: .utf8)
        app.open([file], in: wc)
        layout()
        tv.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        run("cover")
        XCTAssertEqual(doc.text, "xa,b")
        let window = wc.window!
        XCTAssertTrue(window.undoManager === doc.undoManager)
        XCTAssertTrue(try XCTUnwrap(focus).tryToPerform(Selector(("undo:")), with: nil))
        XCTAssertEqual(doc.text, "a,b")
        assertCovered(true, "undo")
        XCTAssertTrue(try XCTUnwrap(focus).tryToPerform(Selector(("redo:")), with: nil))
        XCTAssertEqual(doc.text, "xa,b")
        wc.saveDocument(nil)
        layout()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "xa,b")
        XCTAssertFalse(doc.isDirty)
        assertCovered(true, "save")
        XCTAssertTrue(focus === wc.cover)
        // The line commands of the menu have no line to work on.
        wc.toggleChecklist(nil)
        XCTAssertEqual(doc.text, "xa,b")
        let item = NSMenuItem(title: "", action: #selector(ZNotesListActions.toggleChecklist(_:)), keyEquivalent: "")
        XCTAssertFalse(wc.validateMenuItem(item))
    }

    func testCommandsThatNeedTheTextUncoverIt() throws {
        let bar = wc.findBar
        let commands: [(String, () -> Void)] = [
            ("find", { self.wc.showFindBar(nil) }), ("replace", { self.wc.showReplaceBar(nil) }),
            ("next", { self.wc.findNextMatch(nil) }), ("previous", { self.wc.findPreviousMatch(nil) }),
            ("the button of the bar", { bar.findNext(nil) }), ("replace one", { bar.replaceOne(nil) }),
            ("replace all", { self.wc.replaceAllMatches(nil) }), ("use the selection", { self.wc.useSelectionForFind(nil) }),
            ("typing in the bar", { bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: bar.findField)) }),
            ("go to line", {
                self.wc.goToLine(nil)
                if let sheet = self.wc.window!.attachedSheet { self.wc.window!.endSheet(sheet, returnCode: .cancel) }
            }),
        ]
        for (name, command) in commands {
            bar.findField.stringValue = "1"
            bar.replaceField.stringValue = "1"
            run("cover")
            assertCovered(true, name)
            command()
            layout()
            assertCovered(false, name)
        }
        // Showing the panel leaves the open bar but takes the focus from it; closing the bar gives the focus to the panel.
        wc.showFindBar(nil)
        XCTAssertFalse(focus === tv)
        run("cover")
        XCTAssertTrue(focus === wc.cover)
        XCTAssertFalse(bar.isHidden)
        assertCovered(true)
        XCTAssertLessThan(wc.cover!.frame.height, wc.editorHost.bounds.height)
        bar.close(nil)
        layout()
        assertCovered(true)
        XCTAssertEqual(wc.cover!.frame, wc.editorHost.bounds)
        XCTAssertTrue(focus === wc.cover)
    }

    func testDisablingThePluginShowsTheText() throws {
        run("cover")
        runtime.disable(id)
        layout()
        assertCovered(false)
        XCTAssertTrue(focus === tv)
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(doc.text, "a,b\n1,2\n3,4")
    }

    /// The text is where it was, also in a tab first shown with the panel over it.
    func testTheTextKeepsItsPlaceUnderTheCover() throws {
        wc.addDocument(app.makeUntitledDocument(text: (0..<500).map { "line \($0)" }.joined(separator: "\n")))
        layout()
        doc.pluginScroll(to: 2000, center: false)
        layout()
        let top = try XCTUnwrap(doc.pluginVisibleRange()).location
        XCTAssertGreaterThan(top, 1000)
        run("cover")
        XCTAssertNil(doc.pluginVisibleRange(), "no text is visible")
        run("cover-hide")
        XCTAssertEqual(doc.pluginVisibleRange()?.location, top)
        run("cover")
        wc.activate(0)
        layout()
        wc.activate(1)
        layout()
        run("cover-hide")
        XCTAssertEqual(doc.pluginVisibleRange()?.location, top)
    }

    /// The window gets narrower, the text changes and a plugin scrolls it, all behind the panel.
    func testTheTextMovesBehindTheCover() throws {
        let line = String(repeating: "word ", count: 30)
        wc.addDocument(app.makeUntitledDocument(text: (0..<500).map { "\($0) \(line)" }.joined(separator: "\n")))
        layout()
        let text = doc.text as NSString, start = { (n: Int) in text.range(of: "\n\(n) ").location + 1 }
        doc.pluginScroll(to: start(200), center: false)
        layout()
        func top() -> Int? { doc.top.map { $0.line } }
        XCTAssertEqual(top(), 200)
        run("cover")
        XCTAssertEqual(top(), 200)
        wc.window!.setFrame(NSRect(x: 100, y: 100, width: 700, height: 500), display: true)
        layout()
        XCTAssertEqual(top(), 200, "another width")
        XCTAssertTrue(doc.editor!.textView.apply([TextEdit(NSRange(location: 0, length: 0), "new\n")]))
        layout()
        XCTAssertEqual(top(), 201, "a line above")
        run("cover-hide")
        wait("the row is back") { doc.pluginVisibleRange()?.location == start(200) + 4 }
        run("cover")
        doc.pluginScroll(to: start(300) + 4, center: false)
        XCTAssertEqual(top(), 301, "scrolled by a plugin")
        run("cover-hide")
        wait("the scrolled row is back") { doc.pluginVisibleRange()?.location == start(300) + 4 }
    }

    // MARK: Status bar

    func testStatusIsShownInItsTab() throws {
        let label = wc.statusBar.pluginStatus
        XCTAssertTrue(label.isHidden)
        run("status")
        XCTAssertTrue(label.isHidden)
        func waitForStatus(_ text: String, _ message: String, line: UInt = #line) {
            wait(message, line: line) { label.stringValue == text && label.isHidden == text.isEmpty }
        }
        run("status:2, name")
        waitForStatus("2, name", "shown")
        let position = try XCTUnwrap(wc.statusBar.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("Стр") || $0.stringValue.hasPrefix("Ln") })
        XCTAssertGreaterThanOrEqual(label.frame.minX, position.frame.maxX)
        XCTAssertGreaterThanOrEqual(position.frame.width, position.fittingSize.width.rounded(.down), "the caret position is whole")
        XCTAssertGreaterThanOrEqual(label.frame.width, label.fittingSize.width.rounded(.down), "a short text is whole")

        let long = String(repeating: "a long reason ", count: 40).trimmingCharacters(in: .whitespaces)
        run("status:\(long)")
        waitForStatus(long, "a long text")
        wc.statusBar.layoutSubtreeIfNeeded()
        XCTAssertEqual(label.toolTip, long)
        XCTAssertEqual(label.accessibilityValue(), long)
        XCTAssertLessThan(label.frame.width, label.fittingSize.width, "cut off")
        XCTAssertLessThanOrEqual(label.frame.maxX, wc.statusBar.languageButton.frame.minX)
        XCTAssertGreaterThanOrEqual(position.frame.width, position.fittingSize.width.rounded(.down))

        wc.addDocument(app.makeUntitledDocument(text: "second"))
        waitForStatus("", "another tab")
        wc.activate(0)
        waitForStatus(long, "the first tab again")
        run("status")
        waitForStatus("", "removed")
        XCTAssertNil(label.toolTip)
        run("status:x")
        waitForStatus("x", "set again")
        runtime.disable(id)
        waitForStatus("", "the plugin is off")
    }

    // MARK: Commands for any tab

    func testTheMenuOfATabThePluginIsNotAttachedTo() throws {
        func item(_ title: String) throws -> NSMenuItem {
            let menu = try XCTUnwrap(wc.menuBar.menus.first { $0.identifier == MenuBuilder.pluginsMenuID })
            let sub = try XCTUnwrap(menu.items.first { $0.submenu?.identifier?.rawValue == id }?.submenu)
            return try XCTUnwrap(title.isEmpty ? sub.items.last : sub.items.first { $0.title == title })
        }
        app.plugins!.refreshUI()
        XCTAssertTrue(try item("cover").isEnabled)
        XCTAssertFalse(try item("cover-hide").isEnabled)
        XCTAssertFalse(try item("swap").isEnabled)
        XCTAssertEqual(try item("").state, .off)
        let cover = try item("cover")
        _ = cover.target?.perform(cover.action, with: cover)
        layout()
        app.plugins!.refreshUI()
        assertCovered(true)
        XCTAssertTrue(try item("cover-hide").isEnabled, "attached until the tab closes")
        XCTAssertEqual(try item("").state, .on)
        let toggle = try item("")
        _ = toggle.target?.perform(toggle.action, with: toggle)
        layout()
        app.plugins!.refreshUI()
        assertCovered(false)
        XCTAssertFalse(try item("cover-hide").isEnabled, "the user detached it")
    }
}
