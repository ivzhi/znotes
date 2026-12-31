import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// Plugin panels and scrolling in a real window: exact scroll_to / visible_range, panels next to the editor, the divider.
final class PluginPanelTests: XCTestCase {
    private static var keepAlive: [Any] = []
    private static let library: URL = {
        let pkg = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let lib = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-panel-fixture-\(UUID().uuidString).dylib")
        removeAtExit(lib)
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        cc.arguments = ["clang", "-dynamiclib", "-O1", "-DFIX_PANELS",
                        "-I", pkg.appendingPathComponent("Sources/ZNotesPluginABI/include").path,
                        pkg.appendingPathComponent("Tests/Fixtures/ZNTestPluginC/fixture.c").path, "-o", lib.path]
        try! cc.run()
        cc.waitUntilExit()
        return lib
    }()

    private let id = "dev.znotes.panelfixture"
    private var support: URL!
    private var app: AppController!
    private var wc: MainWindowController!
    private var runtime: PluginRuntime { app.plugins!.runtime }
    private var host: ZnHostApiV1 { PluginRuntime.hostTable.pointee }
    private var plugin: UInt64 { runtime.instances[id]!.handle }
    private var doc: Document { wc.activeDocument! }
    private var tv: ZTextView { doc.editor!.textView }
    private var clip: NSClipView { doc.editor!.scrollView.contentView }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-panels-\(UUID().uuidString)")
        let src = support.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        Self.keepAlive.append(app!)
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        try FileManager.default.copyItem(at: Self.library, to: src.appendingPathComponent("libfixture.dylib"))
        try """
        {"id": "\(id)", "name": "Panels", "version": "1.0.0", "api_version": 1, "library": "libfixture.dylib", "activation": "global"}
        """.write(to: src.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        try runtime.store.install(try runtime.store.inspect(src), stripQuarantine: true)
        try runtime.enable(id)
        wc = openWindow()
    }

    override func tearDownWithError() throws {
        runtime.disable(id)
        for w in app.windowControllers {
            // The windows outlive the test (keepAlive), their documents do not: no text view may stay the first responder.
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

    private func openWindow(text: String = "") -> MainWindowController {
        let w = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 900, height: 500))
        Self.keepAlive.append(w)
        w.addDocument(app.makeUntitledDocument(text: text))
        w.showWindow(nil)
        w.rootView.layoutSubtreeIfNeeded()
        return w
    }

    private func show(_ text: String) {
        wc.addDocument(app.makeUntitledDocument(text: text))
        layout()
    }

    private func layout() {
        wc.rootView.layoutSubtreeIfNeeded()
        tv.textLayoutManager?.textViewportLayoutController.layoutViewport()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }

    private func run(_ command: String) {
        XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: command, doc: doc), ZnStatus(ZN_OK), command)
        layout()
    }

    private func visibleRange() -> NSRange {
        var r = ZnRange()
        XCTAssertEqual(host.visible_range!(plugin, runtime.handle(for: doc), &r), ZnStatus(ZN_OK))
        return NSRange(location: Int(r.start), length: Int(r.len))
    }

    private func scroll(to offset: Int, center: Bool = false) {
        XCTAssertEqual(host.scroll_to!(plugin, runtime.handle(for: doc), UInt32(offset), center ? 1 : 0), ZnStatus(ZN_OK))
    }

    // MARK: Scrolling (criterion 5)

    private let prose = (0..<400).map { i in
        // Short lines and wrapped paragraphs of different lengths, some of them taller than the window.
        i % 7 == 3 ? String(repeating: "слово\(i) ", count: 60 + i * 3 % 900) : "строка \(i)"
    }.joined(separator: "\n")

    func testScrollToPutsTheScreenLineOnTop() throws {
        show(prose)
        let ns = prose as NSString
        // Far jumps first: nothing in between has been laid out.
        for at in [0.7, 0.2, 0.9, 0.5, 0.05, 0.33, 0.62] {
            let offset = Int(Double(ns.length) * at)
            scroll(to: offset)
            layout()
            let r = visibleRange()
            XCTAssertTrue(r.location <= offset && offset < NSMaxRange(r), "\(offset) in \(r)")
            let line = try XCTUnwrap(ScreenLine.containing(offset, in: tv))
            XCTAssertEqual(r.location, line.range.location, "the range starts with the line of the offset")
            XCTAssertEqual(line.rect.minY, clip.bounds.minY, accuracy: 0.5)
            // Stable: scrolling to the start of the visible range does not move anything.
            let y = clip.bounds.minY
            scroll(to: r.location)
            XCTAssertEqual(clip.bounds.minY, y, accuracy: 0.5)
            XCTAssertEqual(visibleRange().location, r.location)
        }
    }

    func testScrollInsideOneLongWrappedParagraph() throws {
        let text = String(repeating: "длинный абзац без переводов строк ", count: 700)
        show(text)
        scroll(to: 12_000)
        layout()
        let r = visibleRange()
        XCTAssertGreaterThan(r.location, 11_000, "not the start of the paragraph")
        XCTAssertLessThanOrEqual(r.location, 12_000)
        XCTAssertLessThan(NSMaxRange(r), (text as NSString).length, "not its end either")
        // The next screen line is a different position.
        let next = try XCTUnwrap(ScreenLine.containing(r.location, in: tv)).range
        scroll(to: NSMaxRange(next))
        XCTAssertEqual(visibleRange().location, NSMaxRange(next))
    }

    func testScrollAtTheEndCenterAndEmptyText() throws {
        show(prose + "\n")
        let length = tv.text.length
        scroll(to: length)
        layout()
        XCTAssertEqual(NSMaxRange(visibleRange()), length, "the end of the document stays at the bottom")
        XCTAssertEqual(clip.bounds.maxY, tv.frame.height, accuracy: 1)
        let mid = length / 2
        scroll(to: mid, center: true)
        layout()
        let line = try XCTUnwrap(ScreenLine.containing(mid, in: tv))
        XCTAssertEqual(line.rect.midY, clip.bounds.midY, accuracy: 1)
        XCTAssertEqual(host.scroll_to!(plugin, runtime.handle(for: doc), UInt32(length + 1), 0), ZnStatus(ZN_ERR_OUT_OF_RANGE))
        show("")
        scroll(to: 0)
        XCTAssertEqual(visibleRange(), NSRange(location: 0, length: 0))
    }

    // MARK: Panels (criteria 1, 8)

    func testPanelsOnBothEdgesBelongToTheirTabAndWindow() throws {
        let first = doc
        run("panel-side-right")
        let split = wc.sideSplit
        XCTAssertEqual(split.panel.frame.width, 220, accuracy: 0.5)
        XCTAssertEqual(split.panel.frame.maxX, split.bounds.maxX, accuracy: 0.5)
        XCTAssertEqual(doc.editor!.scrollView.frame.width, split.bounds.width - 220 - split.dividerThickness, accuracy: 0.5)
        run("panel-side-left")
        XCTAssertEqual(split.panel.frame.minX, 0)
        XCTAssertEqual(split.primary.frame.minX, 220 + split.dividerThickness, accuracy: 0.5)
        run("panel-split-right")
        XCTAssertEqual(split.panel.frame.width, split.bounds.width / 2, accuracy: 1)
        XCTAssertGreaterThan(split.panel.frame.minX, split.primary.frame.minX)
        run("panel-split-left")
        XCTAssertLessThan(split.panel.frame.minX, split.primary.frame.minX)
        XCTAssertEqual(split.panel.subviews.count, 1, "only the visible panel's container")

        // Another tab has none, the first one keeps its own.
        show("second")
        XCTAssertTrue(split.panel.isHidden)
        XCTAssertEqual(doc.editor!.scrollView.frame.width, split.bounds.width, accuracy: 0.5)
        run("panel-show-side")
        XCTAssertEqual(wc.shownPanel?.kind, .side)
        wc.activate(0)
        XCTAssertTrue(doc === first)
        XCTAssertEqual(wc.shownPanel?.kind, .split)
        XCTAssertEqual(wc.shownPanel?.edge, .left)
        // Another window too.
        let other = openWindow(text: "other window")
        XCTAssertTrue(other.sideSplit.panel.isHidden)
        XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: "panel-show-side", doc: other.activeDocument!), ZnStatus(ZN_OK))
        XCTAssertEqual(other.shownPanel?.kind, .side)
        XCTAssertEqual(wc.shownPanel?.kind, .split)
        // Closing the tab takes its panel away.
        wc.removeTab(at: 0)
        XCTAssertEqual(wc.shownPanel?.kind, .side)
        runtime.disable(id)
        XCTAssertNil(wc.shownPanel)
        XCTAssertTrue(split.panel.isHidden && other.sideSplit.panel.isHidden)
        XCTAssertEqual(split.panel.subviews.count, 0)
        try runtime.enable(id)
        XCTAssertEqual(wc.shownPanel?.kind, .side, "comes back with the plugin")
    }

    func testDraggingResizingTheWindowAndCollapsing() throws {
        for (command, left) in [("panel-split-right", false), ("panel-split-left", true)] {
            run(command)
            let split = wc.sideSplit
            func drag(_ width: CGFloat) {
                split.setPosition(left ? width : split.bounds.width - split.dividerThickness - width, ofDividerAt: 0)
                layout()
            }
            let window = wc.window!
            func resize(_ width: CGFloat) {
                window.setFrame(NSRect(x: 100, y: 100, width: width, height: 500), display: true)
                layout()
            }
            // Half follows the window until the user chooses a width.
            resize(1200)
            XCTAssertEqual(split.panel.frame.width, split.bounds.width / 2, accuracy: 1, command)
            XCTAssertEqual(wc.shownPanel?.size, 0)
            drag(500)
            XCTAssertEqual(split.panel.frame.width, 500, accuracy: 1, command)
            XCTAssertEqual(wc.shownPanel?.size ?? 0, 500, accuracy: 1)
            // Too narrow a window: the text keeps some width, and the wish is not forgotten.
            resize(450)
            XCTAssertGreaterThanOrEqual(split.primary.frame.width, 99)
            XCTAssertEqual(wc.shownPanel?.size ?? 0, 500, accuracy: 1)
            resize(1200)
            XCTAssertEqual(split.panel.frame.width, 500, accuracy: 1, command)
            // Dragged to the edge: hidden, the text has the whole width, the plugin can show it again.
            drag(0)
            XCTAssertNil(wc.shownPanel, command)
            XCTAssertTrue(split.panel.isHidden)
            XCTAssertEqual(doc.editor!.scrollView.frame.width, split.bounds.width, accuracy: 0.5)
            XCTAssertEqual(runtime.tabStates[doc.id]?[id]?.panels?.first { $0.id == "split" }?.visible, false)
            run("panel-show-split")
            XCTAssertFalse(split.panel.isHidden)
            XCTAssertEqual(split.panel.frame.width, 500, accuracy: 1, command)
            resize(900)
        }
        // A side panel's width becomes the default of the window's next side panels and goes to the session.
        run("panel-side-right")
        wc.sideSplit.setPosition(wc.sideSplit.bounds.width - 301, ofDividerAt: 0)
        layout()
        XCTAssertEqual(wc.sessionState().sidePanel.size, 300, accuracy: 1)
        show("next")
        run("panel-show-side")
        XCTAssertEqual(wc.sideSplit.panel.frame.width, 300, accuracy: 1)
    }

    /// Tells the events of a test in the system queue from those of the real mouse, which have running numbers counted from the start
    /// of the session. A posted event keeps only 16 bits of its number.
    private static let ownEventNumber = -0x5A4E

    private func mouse(_ type: NSEvent.EventType, x: CGFloat, number: Int) -> NSEvent {
        let split = wc.sideSplit
        return NSEvent.mouseEvent(with: type, location: split.convert(NSPoint(x: x, y: split.bounds.midY), to: nil), modifierFlags: [],
                                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: wc.window!.windowNumber, context: nil,
                                  eventNumber: number, clickCount: 1, pressure: 1)!
    }

    private func takeMouseEvents() -> [NSEvent] {
        var events: [NSEvent] = []
        while let e = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: nil, inMode: .default, dequeue: true) {
            events.append(e)
        }
        return events
    }

    /// While `body` runs, whoever tracks the mouse gets `events` from NSApp first, in this order; when they are over, it
    /// waits for the system queue as usual. Returns the events nobody took.
    private func withMouseEvents(_ events: [NSEvent], _ body: () -> Void) -> [NSEvent] {
        typealias Next = @convention(c) (NSApplication, Selector, NSEvent.EventTypeMask, Date?, RunLoop.Mode, Bool) -> NSEvent?
        let selector = #selector(NSApplication.nextEvent(matching:until:inMode:dequeue:))
        let method = class_getInstanceMethod(NSApplication.self, selector)!
        let original = method_getImplementation(method)
        let system = unsafeBitCast(original, to: Next.self)
        var left = events
        let next: @convention(block) (NSApplication, NSEvent.EventTypeMask, Date?, RunLoop.Mode, Bool) -> NSEvent? = { app, mask, until, mode, dequeue in
            guard let i = left.firstIndex(where: { mask.contains(NSEvent.EventTypeMask(type: $0.type)) }) else {
                return system(app, selector, mask, until, mode, dequeue)
            }
            return dequeue ? left.remove(at: i) : left[i]
        }
        let replacement = imp_implementationWithBlock(next)
        method_setImplementation(method, replacement)
        defer {
            method_setImplementation(method, original)
            imp_removeBlock(replacement)
        }
        body()
        return left
    }

    /// Drags the divider with mouse events, step by step, so that the panel gets these widths. The events do not go
    /// through the system queue: that one also gets the mouse of whoever sits at the computer, and on CI machines the
    /// button release posted there did not reach the view twice (IVZH-359, IVZH-413). `extraStep` is a step after the release.
    /// Without `release` the button release of the drag is lost.
    private func dragWithMouse(to widths: [CGFloat], release: Bool = true, extraStep: CGFloat? = nil, deadline: TimeInterval = 5,
                               file: StaticString = #filePath, line: UInt = #line) {
        let split = wc.sideSplit, thickness = split.dividerThickness
        func event(_ type: NSEvent.EventType, _ width: CGFloat) -> NSEvent {
            let x = split.panelFirst ? width + thickness / 2 : split.bounds.width - width - thickness / 2
            return mouse(type, x: x, number: 0)
        }
        let start = event(.leftMouseDown, split.panel.frame.width), end = event(.leftMouseUp, widths.last!)
        var events = widths.map { event(.leftMouseDragged, $0) }
        if release { events.append(end) }
        if let extraStep { events.append(event(.leftMouseDragged, extraStep)) }
        let left = withMouseEvents(events) {
            withDragDeadline(deadline, releaseAt: end.locationInWindow, in: wc.window!, file: file, line: line) {
                split.mouseDown(with: start)
            }
        }
        XCTAssertEqual(left.count, 0, "the drag was tracked to the end", file: file, line: line)
        layout()
    }

    func testDragWithTheMouseIgnoresTheMouseOfTheUser() {
        run("panel-split-right")
        let split = wc.sideSplit
        // Waiting in the system queue: the first would end the drag before its first step, the second would drag further.
        for e in [mouse(.leftMouseUp, x: 10, number: 17), mouse(.leftMouseDragged, x: 20, number: 18), mouse(.leftMouseUp, x: 20, number: 19)] {
            NSApp.postEvent(e, atStart: false)
        }
        defer { _ = takeMouseEvents() }
        dragWithMouse(to: [300])
        XCTAssertEqual(split.panel.frame.width, 300, accuracy: 1, "the drag took the events of the user")
        // An event of the drag itself that nobody took is still a failure.
        let notTracked = XCTExpectedFailure.Options()
        notTracked.issueMatcher = { $0.compactDescription.contains("tracked to the end") } // not a drag that never ends
        XCTExpectFailure("the drag was not tracked to the end", options: notTracked) {
            dragWithMouse(to: [300], extraStep: 850)
        }
        XCTAssertEqual(split.panel.frame.width, 300, accuracy: 1, "the drag went on after its release")
    }

    func testDragWhoseReleaseIsLostFailsInsteadOfWaiting() {
        run("panel-split-right")
        let lost = XCTExpectedFailure.Options()
        lost.issueMatcher = { $0.compactDescription.contains("its button release never arrived") }
        XCTExpectFailure("the drag never ends by itself", options: lost) {
            dragWithMouse(to: [300], release: false, deadline: 1)
        }
        XCTAssertLessThan(wc.sideSplit.panel.frame.width, wc.sideSplit.bounds.width / 2 - 20, "the drag up to there was tracked")
    }

    /// The widths on the way to the edge are not the user's choice: the panel comes back as wide as before the drag.
    func testPanelClosedWithTheMouseKeepsItsWidth() {
        func savedSize(_ panel: String) -> Double? { runtime.tabStates[doc.id]?[id]?.panels?.first { $0.id == panel }?.size }
        let split = wc.sideSplit
        let toTheEdge: [CGFloat] = [350, 250, 180, 120, 90, 60, 30, 5]
        for command in ["panel-split-right", "panel-split-left"] {
            run(command)
            dragWithMouse(to: toTheEdge)
            XCTAssertNil(wc.shownPanel, command)
            XCTAssertTrue(split.panel.isHidden, command)
            XCTAssertEqual(savedSize("split"), 0, "\(command): still half of the window")
            run("panel-show-split")
            XCTAssertEqual(split.panel.frame.width, split.bounds.width / 2, accuracy: 1, command)
            // A width the user did choose; towards the edge and back in one drag changes only the width.
            dragWithMouse(to: [400, 340])
            XCTAssertLessThan(split.panel.frame.width, split.bounds.width / 2 - 20, command)
            XCTAssertEqual(savedSize("split") ?? 0, split.panel.frame.width, accuracy: 0.5, command)
            dragWithMouse(to: toTheEdge + [60, 150, 300])
            XCTAssertEqual(wc.shownPanel?.id, "split", command)
            XCTAssertEqual(split.panel.subviews.count, 1, command)
            let chosen = split.panel.frame.width
            XCTAssertGreaterThan(chosen, 100, command)
            XCTAssertEqual(savedSize("split") ?? 0, chosen, accuracy: 0.5, command)
            dragWithMouse(to: toTheEdge)
            XCTAssertNil(wc.shownPanel, command)
            XCTAssertEqual(savedSize("split") ?? 0, chosen, accuracy: 0.5, command)
            run("panel-show-split")
            XCTAssertEqual(split.panel.frame.width, chosen, accuracy: 0.5, command)
        }
        // Side panel: the default of the window's next side panels stays too.
        for command in ["panel-side-right", "panel-side-left"] {
            run(command)
            XCTAssertEqual(split.panel.frame.width, 220, accuracy: 1, command)
            dragWithMouse(to: [180, 120, 90, 60, 30, 5])
            XCTAssertNil(wc.shownPanel, command)
            XCTAssertEqual(savedSize("side"), 220, command)
            XCTAssertEqual(wc.sessionState().sidePanel.size, 220, command)
            run("panel-show-side")
            XCTAssertEqual(split.panel.frame.width, 220, accuracy: 1, command)
        }
        // A panel of another width than the window's default: closing it changes neither.
        let first = wc.activeIndex
        split.setPosition(300, ofDividerAt: 0) // the panel is on the left
        show("next")
        run("panel-side-left")
        split.setPosition(180, ofDividerAt: 0)
        wc.activate(first)
        layout()
        XCTAssertEqual(split.panel.frame.width, 300, accuracy: 1)
        dragWithMouse(to: toTheEdge)
        XCTAssertNil(wc.shownPanel)
        XCTAssertEqual(savedSize("side") ?? 0, 300, accuracy: 1)
        XCTAssertEqual(wc.sessionState().sidePanel.size, 180, accuracy: 1)
        // A drag that leaves the panel open does change the default.
        run("panel-show-side")
        dragWithMouse(to: [280, 250])
        XCTAssertLessThan(split.panel.frame.width, 290)
        XCTAssertEqual(wc.sessionState().sidePanel.size, split.panel.frame.width, accuracy: 0.5)
    }

    /// Not a scroll, but other lines are visible: a synchronized panel must hear of it.
    func testScrollEventWhenTheTextAreaChangesItsHeight() throws {
        let (log, clear) = try fixtureLog()
        show(prose)
        settle()
        clear()
        wc.window!.setFrame(NSRect(x: 100, y: 100, width: 900, height: 420), display: true)
        settle()
        XCTAssertTrue(log().contains("ev7 "), log())
        clear()
        settle()
        XCTAssertFalse(log().contains("ev7 "), "nothing changed")
    }

    /// TextKit replaces an estimated line height with the real one: other lines are visible at the same scroll position.
    /// A synchronized panel must hear of it (after a restart it kept showing the lines before the correction).
    func testScrollEventWhenLinesMoveUnderTheSameScrollPosition() throws {
        let (log, clear) = try fixtureLog()
        show((0..<300).map { "line \($0)" }.joined(separator: "\n"))
        scroll(to: 1000)
        settle()
        let y = clip.bounds.minY, before = visibleRange()
        clear()
        // Taller visible lines: the text and its revision stay the same, the layout does not.
        tv.textStorage!.addAttribute(.font, value: NSFont.systemFont(ofSize: 40), range: NSRange(location: before.location, length: 40))
        settle()
        XCTAssertEqual(clip.bounds.minY, y, "not scrolled")
        XCTAssertNotEqual(visibleRange(), before)
        XCTAssertTrue(log().contains("ev7 "), log())
        clear()
        tv.needsLayout = true
        settle()
        XCTAssertFalse(log().contains("ev7 "), "nothing moved: \(log())")
    }

    /// TEXT_CHANGED comes before the layout, so `visible_range` is still the old one there. When the edit changed the
    /// range, a SCROLL follows and its handler gets the new one.
    func testScrollEventAfterAnEditThatMovesTheVisibleLines() throws {
        let (log, clear) = try fixtureLog()
        try recordRanges(true)
        let lines = (0..<300).map { "line \($0)" }.joined(separator: "\n")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("znotes-visible-range-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("a\nb\nc\n", forType: .string)
        for top in [0, 1000] {
            show(lines)
            tv.pasteboard = pasteboard
            scroll(to: top)
            settle()
            let caret = visibleRange().location + 20
            tv.setSelectedRange(NSRange(location: caret, length: 0))
            settle()
            let edits: [(String, () -> Void)] = [
                ("typing", { self.tv.insertText("x\ny\nz\n", replacementRange: self.tv.selectedRange()) }),
                ("undo", { self.doc.undoManager.undo() }),
                ("paste", { self.tv.paste(nil) }),
                ("undo of the paste", { self.doc.undoManager.undo() }),
                ("deletion", {
                    self.tv.setSelectedRange(NSRange(location: caret, length: 40))
                    self.tv.deleteBackward(nil)
                }),
                ("undo of the deletion", { self.doc.undoManager.undo() }),
            ]
            for (name, edit) in edits {
                let name = "\(name) at \(top)", before = visibleRange()
                clear()
                edit()
                // The SCROLL comes a few turns of the run loop after the edit, later than `settle` on a loaded machine.
                // The wait does not read the range as a plugin does: that would make the runtime send one more SCROLL.
                waitUntil {
                    guard let now = doc.pluginVisibleRange(), now != before else { return false }
                    return log().split(separator: " ").last { $0.contains(":") } == "7:\(now.location)+\(now.length)"
                }
                settle()
                let after = visibleRange(), told = log().split(separator: " ").filter { $0.contains(":") }
                XCTAssertNotEqual(after, before, name)
                XCTAssertTrue(told.first?.hasPrefix("3:") == true, "\(name): \(told)")
                XCTAssertEqual(told.last, "7:\(after.location)+\(after.length)", "\(name): \(told)")
            }
        }
    }

    /// No SCROLL for an edit that leaves the visible range as it was.
    func testNoScrollEventAfterAnEditThatKeepsTheVisibleRange() throws {
        let (log, clear) = try fixtureLog()
        show((0..<300).map { "line \($0)" }.joined(separator: "\n"))
        settle()
        let before = visibleRange()
        for (name, range) in [("the same length", NSRange(location: 1, length: 1)),
                              ("below the visible part", NSRange(location: tv.text.length - 1, length: 0))] {
            clear()
            tv.textStorage!.replaceCharacters(in: range, with: "x")
            settle()
            XCTAssertEqual(visibleRange(), before, name)
            XCTAssertTrue(log().contains("ev3 "), "\(name): \(log())")
            XCTAssertFalse(log().contains("ev7 "), "\(name): \(log())")
        }
    }

    /// Edits in a row without a layout between them: `visible_range` may be a mix of old and new in TEXT_CHANGED. The plugin
    /// hears of the final range even if it is the one before the edits.
    func testLastRangeIsReportedAfterEditsInARow() throws {
        let (log, clear) = try fixtureLog()
        show((0..<300).map { "line \($0)" }.joined(separator: "\n"))
        settle()
        try recordRanges(true)
        let before = visibleRange()
        clear()
        tv.textStorage!.replaceCharacters(in: NSRange(location: 3, length: 0), with: "q\nq\n")
        tv.textStorage!.replaceCharacters(in: NSRange(location: 3, length: 4), with: "")
        settle()
        XCTAssertEqual(visibleRange(), before)
        let told = log().split(separator: " ").filter { $0.contains(":") }
        XCTAssertTrue(told.dropLast().contains { $0 != "3:\(before.location)+\(before.length)" }, "no mix: \(told)")
        XCTAssertEqual(told.last, "7:\(before.location)+\(before.length)", "\(told)")
    }

    private func recordRanges(_ on: Bool) throws {
        typealias Record = @convention(c) (Bool) -> Void
        let lib = runtime.instances[id]!.directory.appendingPathComponent("libfixture.dylib").path
        let h = try XCTUnwrap(dlopen(lib, RTLD_NOW | RTLD_NOLOAD))
        unsafeBitCast(dlsym(h, "fixture_record_ranges"), to: Record.self)(on)
    }

    /// Runs the run loop until `done`. The deadline only stops a hung test: the assertions after it report what is wrong.
    private func waitUntil(_ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func settle() { layout(); RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }

    /// Events the fixture plugin got, and a way to forget them.
    private func fixtureLog() throws -> (read: () -> String, clear: () -> Void) {
        typealias Str = @convention(c) () -> UnsafePointer<CChar>
        typealias Clear = @convention(c) () -> Void
        let lib = runtime.instances[id]!.directory.appendingPathComponent("libfixture.dylib").path
        let h = try XCTUnwrap(dlopen(lib, RTLD_NOW | RTLD_NOLOAD))
        let read = unsafeBitCast(dlsym(h, "fixture_log"), to: Str.self), clear = unsafeBitCast(dlsym(h, "fixture_clear_log"), to: Clear.self)
        return ({ String(cString: read()) }, { clear() })
    }

    func testTextStaysInPlaceWhenAPanelOpensAndCloses() {
        show(prose)
        scroll(to: (prose as NSString).length / 2)
        layout()
        let top = visibleRange().location
        run("panel-split-right")
        let r = visibleRange()
        XCTAssertTrue(NSLocationInRange(top, r), "\(top) in \(r)")
        XCTAssertLessThan(top - r.location, 200, "in the first line")
        run("panel-hide")
        XCTAssertTrue(NSLocationInRange(r.location, visibleRange()))
    }

    func testHorizontalScrollingWithoutWrappingSurvivesAPanel() {
        app.toggleWrapLines(nil)
        XCTAssertFalse(app.settings.wrapLines)
        show((0..<100).map { "\($0) " + String(repeating: "x", count: 300) }.joined(separator: "\n"))
        clip.scroll(to: NSPoint(x: 400, y: 200))
        doc.editor!.scrollView.reflectScrolledClipView(clip)
        layout()
        let width = tv.frame.width
        XCTAssertGreaterThan(width, clip.bounds.width)
        for command in ["panel-split-right", "panel-split-left", "panel-hide"] {
            run(command)
            XCTAssertEqual(clip.bounds.minX, 400, accuracy: 0.5, command)
            XCTAssertGreaterThanOrEqual(tv.frame.width, width - 64, "\(command): the longest line can be reached")
            XCTAssertTrue(doc.editor!.scrollView.hasHorizontalScroller)
        }
    }

    func testFocusLeavesAClosedPanel() throws {
        run("panel-side-right")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 22))
        (wc.shownPanel?.view as? NSView)?.addSubview(field)
        XCTAssertTrue(wc.window!.makeFirstResponder(field))
        run("panel-hide")
        XCTAssertTrue(wc.window!.firstResponder === tv)
        run("panel-show-side")
        XCTAssertTrue(wc.window!.firstResponder === tv, "opening does not take the focus")
    }

    // MARK: Next to the folder tree

    private func resizeWindow(_ width: CGFloat) {
        wc.window!.setFrame(NSRect(x: 100, y: 100, width: width, height: 500), display: true)
        layout()
    }

    /// Tree, text, panel: the widths on the screen now; 0: hidden.
    private var widths: [CGFloat] {
        [wc.treeSplit, wc.sideSplit].map { $0.isPanelShown && !$0.panel.isHidden ? $0.panel.frame.width : 0 } + [doc.editor!.scrollView.frame.width]
    }

    func testTreeTextAndPanelShareTheWindow() {
        run("panel-split-right")
        wc.toggleTree(nil)
        layout()
        XCTAssertEqual(wc.treeSplit.panel.frame.minX, 0, "on the left")
        XCTAssertEqual(widths[0], 220)
        XCTAssertEqual(widths[1], widths[2], accuracy: 2, "half of the rest")
        // First the tree gets narrower, then the panel; both widths come back.
        wc.sideSplit.setPosition(wc.sideSplit.bounds.width - 401, ofDividerAt: 0)
        layout()
        XCTAssertEqual(widths[1], 400, accuracy: 1)
        for (window, tree) in [(900, 220), (782, 220), (740, 178), (702, 140), (600, 140), (462, 140)] as [(CGFloat, CGFloat)] {
            resizeWindow(window)
            XCTAssertEqual(widths[0], tree, accuracy: 1, "\(window)")
            XCTAssertEqual(widths[1], min(400, window - 142 - 160), accuracy: 1, "\(window)")
            XCTAssertGreaterThanOrEqual(widths[2], 159, "\(window): there is room to type")
        }
        resizeWindow(900)
        XCTAssertEqual(widths[0], 220, accuracy: 1)
        XCTAssertEqual(widths[1], 400, accuracy: 1)
    }

    /// Criterion "420 pt": the text always has room, the one opened last is shown, the other one returns.
    func testTreeAndPanelTakeTurnsInANarrowWindow() {
        wc.toggleTree(nil)
        run("panel-split-right")
        resizeWindow(420)
        XCTAssertEqual(widths[0], 0, "the panel was opened last")
        XCTAssertGreaterThan(widths[1], 0)
        XCTAssertGreaterThanOrEqual(widths[2], 99)
        XCTAssertFalse(wc.sessionState().tree!.collapsed, "hidden, not closed")
        XCTAssertEqual(wc.sessionState().tree?.openedLast, false)
        // The tree is asked for: it comes instead of the panel, which stays open for its plugin.
        wc.toggleTree(nil)
        layout()
        XCTAssertGreaterThanOrEqual(widths[0], 140)
        XCTAssertEqual(widths[1], 0)
        XCTAssertGreaterThanOrEqual(widths[2], 160)
        XCTAssertNotNil(wc.shownPanel)
        // The panel is asked for again: it is visible for the plugin, still it comes.
        run("panel-show-split")
        XCTAssertEqual(widths[0], 0)
        XCTAssertGreaterThan(widths[1], 0)
        resizeWindow(461)
        XCTAssertEqual(widths[0], 0)
        resizeWindow(900)
        XCTAssertEqual(widths[0], 220, accuracy: 1)
        XCTAssertGreaterThan(widths[1], 0)
        // One of them closed: the other one has the place.
        resizeWindow(420)
        run("panel-hide")
        XCTAssertGreaterThanOrEqual(widths[0], 140)
        run("panel-show-split")
        XCTAssertEqual(widths[0], 0)
        // Another tab without a panel.
        show("next")
        XCTAssertGreaterThanOrEqual(widths[0], 140)
        wc.toggleTree(nil)
        layout()
        XCTAssertEqual(widths, [0, 0, 420])
        XCTAssertTrue(wc.sessionState().tree!.collapsed)
    }

    /// Coming back by itself (a restart, another tab) is not "opened": the choice of the user stays.
    func testPanelOfAnotherTabDoesNotHideTheTree() {
        run("panel-split-right")
        show("next")
        wc.toggleTree(nil)
        resizeWindow(420)
        wc.activate(0)
        layout()
        XCTAssertGreaterThanOrEqual(widths[0], 140)
        XCTAssertEqual(widths[1], 0)
        let state = wc.sessionState()
        let other = app.makeWindow(frame: wc.window!.frame, tree: state.tree!)
        Self.keepAlive.append(other)
        XCTAssertTrue(other.treeSplit.isPanelShown)
        XCTAssertEqual(other.sessionState().tree, state.tree)
    }

    func testTextStaysInPlaceWhenTheTreeOpensAndCloses() {
        show(prose)
        scroll(to: (prose as NSString).length / 2)
        layout()
        let top = visibleRange().location
        for _ in 0..<3 {
            wc.toggleTree(nil)
            layout()
            let r = visibleRange()
            XCTAssertTrue(NSLocationInRange(top, r), "\(top) in \(r)")
            XCTAssertLessThan(top - r.location, 200, "in the first line")
        }
        // Hidden for lack of room and back.
        run("panel-split-right")
        let line = visibleRange().location
        resizeWindow(420)
        XCTAssertTrue(NSLocationInRange(line, visibleRange()))
        let narrow = visibleRange().location
        resizeWindow(900)
        XCTAssertTrue(NSLocationInRange(narrow, visibleRange()))
    }

    /// The text begins at the edge of the window then: a selection from there must not pull out an empty panel.
    func testTreeThatIsNotThereCannotBePulledOut() throws {
        func drag(from x: CGFloat, to end: CGFloat) throws {
            let window = wc.window!, y = wc.treeSplit.convert(NSPoint(x: 0, y: wc.treeSplit.bounds.midY), to: nil).y
            func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            // Whoever tracks the mouse takes these from the queue.
            for e in [try event(.leftMouseDragged, end), try event(.leftMouseUp, end)] { NSApp.postEvent(e, atStart: false) }
            // The press goes to the view under it, not through the window: within a few points of its edge the window may take
            // it to resize, and then the app never sees it.
            let down = try event(.leftMouseDown, x)
            let view = try XCTUnwrap(window.contentView?.hitTest(down.locationInWindow))
            withDragDeadline(releaseAt: try event(.leftMouseUp, end).locationInWindow, in: window) { view.mouseDown(with: down) }
            while NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: nil, inMode: .default, dequeue: true) != nil {}
            layout()
        }
        show("one two three")
        for x in [0, 1, 2.5] as [CGFloat] {
            try drag(from: x, to: 200)
            XCTAssertTrue(wc.treeSplit.panel.isHidden, "\(x)")
            XCTAssertEqual(wc.treeSplit.primary.frame, wc.treeSplit.bounds, "\(x)")
        }
        XCTAssertNil(wc.folderTree)
        // Open, but there is no room for it.
        wc.toggleTree(nil)
        run("panel-split-right")
        resizeWindow(420)
        XCTAssertFalse(wc.treeSplit.isPanelShown)
        try drag(from: 1, to: 200)
        XCTAssertTrue(wc.treeSplit.panel.isHidden)
        XCTAssertEqual(wc.treeSplit.primary.frame, wc.treeSplit.bounds)
        // On the screen it has its divider.
        resizeWindow(900)
        try drag(from: 220, to: 300)
        XCTAssertEqual(widths[0], 300, accuracy: 4) // the divider is taken a little beside its middle
    }

    func testTreeClosedWithTheDividerKeepsItsWidth() {
        wc.toggleTree(nil)
        wc.treeSplit.setPosition(300, ofDividerAt: 0)
        layout()
        XCTAssertEqual(widths[0], 300, accuracy: 1)
        XCTAssertEqual(wc.sessionState().tree?.width ?? 0, 300, accuracy: 1)
        wc.treeSplit.setPosition(0, ofDividerAt: 0)
        layout()
        XCTAssertEqual(widths[0], 0)
        XCTAssertEqual(widths[2], wc.rootView.bounds.width, accuracy: 0.5)
        XCTAssertTrue(wc.sessionState().tree!.collapsed)
        wc.toggleTree(nil)
        layout()
        XCTAssertEqual(widths[0], 300, accuracy: 1)
    }

    /// NSSplitView draws its divider in a layer of its own, which it moves only when it lays itself out: left alone it stays
    /// over the text of a panel that is gone (IVZH-219).
    func testNoDividerStaysWhenAPanelIsHidden() throws {
        /// The divider lines on the screen, from the left edge of the split.
        func dividers(_ split: PanelSplitView) throws -> [CGFloat] {
            layout()
            wc.window!.displayIfNeeded()
            let panes = split.subviews.compactMap(\.layer)
            return try XCTUnwrap(split.layer?.sublayers).filter { l in
                !panes.contains { $0 === l } && !l.isHidden && (l.backgroundColor?.alpha ?? 0) > 0 && l.frame.intersects(split.bounds)
            }.map(\.frame.minX)
        }
        let side = wc.sideSplit, tree = wc.treeSplit
        XCTAssertEqual(try dividers(side), [])
        for command in ["panel-split-right", "panel-split-left"] {
            run(command)
            let drawn = try dividers(side)
            XCTAssertEqual(drawn, [min(side.primary.frame.maxX, side.panel.frame.maxX)], command)
            // Dragged, then hidden and shown several times.
            side.setPosition(300, ofDividerAt: 0)
            let dragged = try dividers(side)
            XCTAssertEqual(dragged, [min(side.primary.frame.maxX, side.panel.frame.maxX)], command)
            let width = side.panel.frame.width
            for _ in 0..<3 {
                side.state.collapsed = true
                XCTAssertEqual(try dividers(side), [], command)
                XCTAssertEqual(side.primary.frame, side.bounds, command)
                side.state.collapsed = false
                XCTAssertEqual(try dividers(side), dragged, command)
                XCTAssertEqual(side.panel.frame.width, width, accuracy: 0.5, command)
            }
            side.state.collapsed = true
        }
        wc.toggleTree(nil)
        XCTAssertEqual(try dividers(tree), [tree.panel.frame.maxX])
        wc.toggleTree(nil)
        XCTAssertEqual(try dividers(tree), [])
        XCTAssertEqual(tree.primary.frame, tree.bounds)

        // The console: its line moves to the bottom edge with it, it does not stay across the text.
        let bottom = wc.bottomSplit
        func dividerTop() throws -> CGFloat {
            _ = try dividers(bottom)
            let panes = bottom.subviews.compactMap(\.layer)
            return try XCTUnwrap(bottom.layer?.sublayers?.first { l in !panes.contains { $0 === l } }).frame.minY
        }
        bottom.state = PanelState(collapsed: false, size: 150)
        XCTAssertEqual(try dividerTop(), bottom.primary.frame.maxY)
        bottom.state.collapsed = true
        XCTAssertEqual(try dividerTop(), bottom.bounds.height - bottom.dividerThickness)
    }

    /// An edge of the text between two pixels makes AppKit round its scroll position at every opening of the console (IVZH-275).
    func testTheConsoleStandsAtWholePoints() throws {
        let split = wc.bottomSplit
        func assertWhole(_ size: CGFloat, _ message: String, line: UInt = #line) {
            layout()
            XCTAssertEqual(split.primary.frame.height, split.primary.frame.height.rounded(), message, line: line)
            XCTAssertEqual(split.panel.frame.minY, split.primary.frame.maxY + split.dividerThickness, message, line: line)
            XCTAssertEqual(split.panel.frame.maxY, split.bounds.height, message, line: line)
            XCTAssertEqual(split.panel.frame.height, size, accuracy: 0.51, message, line: line)
        }
        // The size of a session written before.
        for size in [150.25, 150.5, 150.75] {
            split.state = PanelState(collapsed: false, size: size)
            assertWhole(size, "\(size)")
            split.state.collapsed = true
            layout()
            split.state.collapsed = false
            assertWhole(size, "\(size), opened again")
        }
        // Dragged to a place between two points.
        func event(_ type: NSEvent.EventType, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: split.convert(NSPoint(x: 50, y: y), to: nil), modifierFlags: [], timestamp: 0,
                                             windowNumber: wc.window!.windowNumber, context: nil, eventNumber: Self.ownEventNumber, clickCount: 1, pressure: 1))
        }
        let from = split.primary.frame.maxY + split.dividerThickness / 2, start = try event(.leftMouseDown, from)
        _ = takeMouseEvents()
        NSApp.postEvent(try event(.leftMouseDragged, from - 30.3), atStart: false)
        let end = try event(.leftMouseUp, from - 30.3)
        NSApp.postEvent(end, atStart: false)
        withDragDeadline(releaseAt: end.locationInWindow, in: wc.window!) { split.mouseDown(with: start) }
        _ = takeMouseEvents()
        XCTAssertGreaterThan(split.panel.frame.height, 160, "dragged") // about 180: in some sessions the system queue shifts the events
        assertWhole(split.panel.frame.height, "dragged")
        XCTAssertEqual(split.state.size, Double(split.panel.frame.height), accuracy: 0.01)
    }

    // MARK: Attachments in the app (criterion 4)

    func testReplacingTheEmptyTabDetachesIt() throws {
        let old = doc, h = runtime.handle(for: old)
        run("panel-side-right")
        let url = support.appendingPathComponent("a.md")
        try "# x".write(to: url, atomically: true, encoding: .utf8)
        app.open([url], in: wc)
        XCTAssertEqual(doc.fileURL?.lastPathComponent, "a.md")
        XCTAssertNil(runtime.document(h), "the replaced tab's handle is stale")
        XCTAssertNil(runtime.tabStates[old.id])
        XCTAssertEqual(runtime.attachedPlugins(doc).map(\.id), [id])
        XCTAssertTrue(wc.sideSplit.panel.isHidden, "the panel belonged to the replaced tab")
    }
}
