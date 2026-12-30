import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// Decorations and commands of znotes from a plugin (the C fixture) to the editor and back: the calls go through the real
/// table of host functions. How it looks is in `DecorationEditorTests`.
final class PluginDecorationTests: DecorationTestCase {
    nonisolated(unsafe) private static var keepAlive: [Any] = []
    private static let library: URL = {
        let lib = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-decofixture-\(UUID().uuidString).dylib")
        removeAtExit(lib)
        let pkg = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        cc.arguments = ["clang", "-dynamiclib", "-O1", "-I", pkg.appendingPathComponent("Sources/ZNotesPluginABI/include").path,
                        pkg.appendingPathComponent("Tests/Fixtures/ZNTestPluginC/fixture.c").path, "-o", lib.path]
        try! cc.run()
        cc.waitUntilExit()
        return lib
    }()

    private let id = "dev.znotes.decofixture"
    private var support: URL!
    private var app: AppController!
    private let ui = PluginTestUI()
    private var runtime: PluginRuntime { app.plugins!.runtime }
    private var plugin: UInt64 { runtime.instances[id]?.handle ?? 0 }
    private var host: ZnHostApiV1 { PluginRuntime.hostTable.pointee }
    private var handle: UInt64 { runtime.handle(for: doc) }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-deco-\(UUID().uuidString)")
        let src = support.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        Self.keepAlive.append(app!)
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        try FileManager.default.copyItem(at: Self.library, to: src.appendingPathComponent("libfixture.dylib"))
        try """
        {"id": "\(id)", "name": "Decorations", "version": "1.0.0", "api_version": 1, "library": "libfixture.dylib", "activation": "global"}
        """.write(to: src.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        try runtime.store.install(try runtime.store.inspect(src), stripQuarantine: true)
        try runtime.enable(id)
    }

    override func tearDown() {
        for i in runtime.instances.keys { runtime.disable(i) }
        for w in app.windowControllers { w.window?.close() }
        super.tearDown()
        Document.onPluginTextChange = nil
        Document.widgetHost = nil
        Document.saver = nil
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
    }

    private func open(_ text: String, caret: Int = 0, ext: String = "txt") {
        make(text, caret: caret, ext: ext)
        attach()
        clearLog()
    }

    private func attach() {
        ui.docs = [doc]
        runtime.ui = ui
        runtime.documentOpened(doc)
    }

    // MARK: The fixture

    private func symbol<T>(_ name: String, as: T.Type) -> T {
        let dir = runtime.store.directory(of: runtime.store.record(id)!)
        return unsafeBitCast(dlsym(dlopen(dir.appendingPathComponent("libfixture.dylib").path, RTLD_NOW | RTLD_NOLOAD), name)!, to: T.self)
    }

    /// What the plugin heard. Only the calls named in `names`, or all.
    private func log(_ names: String...) -> [String] {
        let all = String(cString: symbol("fixture_log", as: (@convention(c) () -> UnsafePointer<CChar>).self)()).split(separator: " ").map(String.init)
        return names.isEmpty ? all : all.filter { entry in names.contains { entry.hasPrefix($0) } }
    }

    private func clearLog() { symbol("fixture_clear_log", as: (@convention(c) () -> Void).self)() }

    // MARK: Calls of the plugin

    private func raw(_ kind: ZnDecorationKind, _ r: NSRange, id: UInt64 = 0) -> ZnDecoration {
        var d = ZnDecoration()
        d.deco_id = id
        d.kind = kind.rawValue
        d.range = ZnRange(start: UInt32(r.location), len: UInt32(r.length))
        return d
    }

    private func raw(_ widget: ZnWidgetKind, _ r: NSRange, id: UInt64, height: Float = 0) -> ZnDecoration {
        var d = raw(ZN_DECO_WIDGET, r, id: id)
        d.widget_kind = widget.rawValue
        d.widget_height = height
        return d
    }

    @discardableResult
    private func send(_ decorations: [ZnDecoration], layer: UInt32 = 0, revision: UInt64? = nil) -> ZnStatus {
        decorations.withUnsafeBufferPointer {
            host.set_decorations!(plugin, handle, revision ?? doc.revision, layer,
                                  ZnArray(ptr: $0.baseAddress, n: $0.count, elem_size: MemoryLayout<ZnDecoration>.stride))
        }
    }

    private func run(_ command: String, _ target: NSRange? = nil, revision: UInt64? = nil) -> ZnStatus {
        var id = command
        return id.withUTF8 { b in
            let s = ZnStr(ptr: UnsafeRawPointer(b.baseAddress)?.assumingMemoryBound(to: CChar.self), len: b.count)
            guard let target else { return host.run_host_command!(plugin, handle, revision ?? doc.revision, s, nil) }
            var r = ZnRange(start: UInt32(target.location), len: UInt32(target.length))
            return host.run_host_command!(plugin, handle, revision ?? doc.revision, s, &r)
        }
    }

    private let ok = ZnStatus(ZN_OK)

    // MARK: Layers

    /// A layer made in the TEXT_CHANGED handler is there when the same key is drawn: no frame shows the source.
    func testLayerFromTextChangedIsDrawnWithTheSameKey() {
        open("**a", caret: 3)
        let real = Document.onPluginTextChange
        Document.onPluginTextChange = { [unowned self] doc, range, text in
            real?(doc, range, text)
            XCTAssertEqual(send([raw(ZN_DECO_HIDE, NSRange(location: 0, length: 2))]), ok)
        }
        send([raw(ZN_DECO_HIDE, NSRange(location: 0, length: 2))])
        settle()
        var frames: [String] = []
        tv.onLayout = { [unowned self] in frames.append(shownText) }
        for letter in ["b", "c"] {
            grouped { tv.insertText(letter, replacementRange: NSRange(location: NSNotFound, length: 0)) }
            window.displayIfNeeded()
            XCTAssertEqual(editor.decorations.layerRevision, doc.revision)
        }
        XCTAssertEqual(Set(frames), ["ab", "abc"])
        // An edit inside the hidden text itself.
        grouped { tv.insertText("x", replacementRange: NSRange(location: 1, length: 0)) }
        window.displayIfNeeded()
        XCTAssertEqual(frames.last, "*abc")
        tv.onLayout = nil
    }

    func testLayerForAnotherRevisionIsRefused() {
        open("**a", caret: 3)
        send([raw(ZN_DECO_HIDE, NSRange(location: 0, length: 2))])
        type("b")
        XCTAssertEqual(send([], revision: doc.revision - 1), ZnStatus(ZN_ERR_STALE_REV))
        XCTAssertEqual(send([raw(ZN_DECO_HIDE, NSRange(location: 0, length: 9))]), ZnStatus(ZN_ERR_OUT_OF_RANGE))
        XCTAssertEqual(shownText, "ab", "the old layer stays")
    }

    /// Criterion 4: a plugin that is off decorates nothing.
    func testDisabledPluginLeavesNoLayers() throws {
        open("**a")
        let hide = [raw(ZN_DECO_HIDE, NSRange(location: 0, length: 2))]
        send(hide)
        send([raw(ZN_WIDGET_CHECKBOX, NSRange(location: 2, length: 1), id: 1)], layer: 1)
        settle()
        XCTAssertEqual(shownText, "▢")
        XCTAssertEqual(host.clear_decorations!(plugin, handle, 1), ok)
        settle()
        XCTAssertEqual(shownText, "a")
        runtime.disable(id)
        settle()
        XCTAssertEqual(shownText, "**a")
        try runtime.enable(id)
        runtime.documentOpened(doc)
        XCTAssertEqual(send(hide), ok)
        settle()
        XCTAssertEqual(shownText, "a")
        runtime.documentClosed(doc)
        settle()
        XCTAssertEqual(shownText, "**a", "detached")
    }

    // MARK: Widgets

    /// One event for a click, and the click of znotes itself on `[ ]` does not act, too.
    func testClickOnACheckboxIsOneEvent() throws {
        open("- [ ] a\n- [x] b", caret: 7, ext: "md")
        var done = raw(ZN_WIDGET_CHECKBOX, NSRange(location: 10, length: 3), id: 8)
        done.widget_flags = UInt32(ZN_WIDGET_CHECKED)
        send([raw(ZN_WIDGET_CHECKBOX, NSRange(location: 2, length: 3), id: 7), done])
        settle()
        drag([point(2, dx: 5)])
        XCTAssertEqual(log("widget"), ["widget7=1"])
        drag([point(10, dx: 5)])
        XCTAssertEqual(log("widget"), ["widget7=1", "widget8=0"])
        XCTAssertEqual(tv.string, "- [ ] a\n- [x] b", "the plugin changes the text, not znotes")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 7, length: 0), "the caret stays")
        drag([point(2, dx: 5), point(7, dx: 0)])
        XCTAssertEqual(log("widget").count, 2, "a drag selects")
        XCTAssertGreaterThan(tv.selectedRange().length, 0)
        // Without the widget znotes acts as always.
        host.clear_decorations!(plugin, handle, 0)
        settle()
        drag([point(3, dx: 2)])
        XCTAssertEqual(tv.string, "- [x] a\n- [x] b")
        XCTAssertEqual(log("widget").count, 2)
    }

    private var views: [NSView] { tv.subviews.filter { Swift.type(of: $0) == NSView.self } }

    /// 7. The same view while `deco_id` stays, in another layer content and at another place, too.
    func testViewOfAWidgetLivesWhileItsIDStays() throws {
        weak var view: NSView?
        // `subviews` returns an autoreleased array: outside of a pool it would hold the view up to the end of the test.
        try autoreleasepool {
            open("a\n1\n2\nb")
            send([raw(ZN_WIDGET_CUSTOM, NSRange(location: 2, length: 3), id: 5, height: 60)])
            settle()
            XCTAssertEqual(log("make"), ["make5"])
            view = try XCTUnwrap(views.first)
            let frame = view!.frame
            XCTAssertEqual(frame.height, 60, accuracy: 1)
            XCTAssertGreaterThan(frame.width, 400, "0 is the rest of the line")
            select(0)
            type("new\n")
            send([raw(ZN_WIDGET_CUSTOM, NSRange(location: 6, length: 3), id: 5, height: 30), raw(ZN_WIDGET_CUSTOM, NSRange(location: 10, length: 1), id: 404)])
            settle()
            XCTAssertTrue(views.first === view)
            XCTAssertEqual(views.count, 1)
            XCTAssertEqual(view!.frame.height, 30, accuracy: 1)
            XCTAssertGreaterThan(view!.frame.minY, frame.minY)
            // An edit takes the widget off, and the next layer brings it back.
            select(7)
            type("x")
            XCTAssertTrue(view!.isHidden)
            send([raw(ZN_WIDGET_CUSTOM, NSRange(location: 6, length: 4), id: 5, height: 30)])
            settle()
            XCTAssertFalse(view!.isHidden)
            XCTAssertEqual(log("make", "release"), ["make5", "make404"], "asked once, also for the one without a view")
            send([])
            settle()
        }
        XCTAssertEqual(log("make", "release"), ["make5", "make404", "release"])
        autoreleasepool { XCTAssertEqual(views.count, 0) }
        autoreleasepool { settle() }
        XCTAssertNil(view, "the host lets it go")
    }

    // MARK: Views under their source (`ZN_WIDGET_BELOW`)

    private let source = NSRange(location: 2, length: 9)
    private func below(_ r: NSRange, height: Float = 60, reveal: NSRange? = nil) -> ZnDecoration {
        var d = raw(ZN_WIDGET_CUSTOM, r, id: 5, height: height), reveal = reveal ?? r
        d.widget_flags = UInt32(ZN_WIDGET_BELOW)
        d.reveal_range = ZnRange(start: UInt32(reveal.location), len: UInt32(reveal.length))
        return d
    }
    private func row(_ line: Int) throws -> DrawnRow {
        let start = editor.lineIndex.start(ofLine: line)
        return try XCTUnwrap(tv.drawnRows.first { $0.range.location == start }, "line \(line)")
    }
    /// The view stands between these two lines, and only the room for it is there.
    private func checkUnder(_ line: Int, height: CGFloat, _ message: String = "", at: UInt = #line) throws {
        let view = try XCTUnwrap(views.first), last = try row(line)
        XCTAssertFalse(view.isHidden, message, line: at)
        XCTAssertEqual(view.frame.height, height, accuracy: 1, message, line: at)
        XCTAssertGreaterThanOrEqual(view.frame.minY, last.maxY, message, line: at)
        XCTAssertLessThan(view.frame.minY, last.maxY + 20, message, line: at)
        guard line + 1 < editor.lineIndex.lineCount else { return }
        let next = try XCTUnwrap(tv.drawnRows.first { $0.minY > last.minY }, line: at)
        XCTAssertEqual(next.minY, view.frame.maxY, accuracy: 1, message, line: at)
    }

    /// The same view goes from the place of the source under it and back, and gets another height there.
    func testViewStandsUnderItsSource() throws {
        open("a\n```\nx\n```\nb\nc")
        send([below(source)])
        settle()
        let view = try XCTUnwrap(views.first), instead = view.frame, plain = try row(0).height
        select(6)
        XCTAssertTrue(views.first === view)
        try checkUnder(3, height: 60)
        XCTAssertEqual(view.frame.width, instead.width, accuracy: 1)
        XCTAssertEqual(view.frame.minX, instead.minX, accuracy: 1)
        for line in 0..<6 { XCTAssertEqual(try row(line).height, plain, accuracy: 0.5, "a row is only its text") }
        let y = try row(2).minY
        send([below(source, height: 130)])
        settle()
        try checkUnder(3, height: 130)
        XCTAssertEqual(try row(2).minY, y, accuracy: 0.5)
        // Typing: the view stays there also before the next layer.
        type("yz")
        try checkUnder(3, height: 130)
        select(6)
        type("\n")
        try checkUnder(4, height: 130)
        send([below(NSRange(location: 2, length: 12), height: 30)])
        select(0)
        XCTAssertEqual(view.frame.height, 30, accuracy: 1)
        XCTAssertEqual(view.frame.minY, instead.minY, accuracy: 1)
        XCTAssertEqual(log("make", "release"), ["make5"])
    }

    func testViewUnderTheLastLineOfTheFile() throws {
        for (end, wraps) in [("", true), ("\n", true), ("", false), ("\n", false)] {
            var settings = AppSettings()
            settings.wrapLines = wraps
            make("a\n```\nx\n```" + end, caret: 6, settings: settings)
            attach()
            send([below(source)])
            settle()
            try checkUnder(3, height: 60, "\(end.isEmpty) \(wraps)")
            XCTAssertGreaterThanOrEqual(tv.frame.height, views[0].frame.maxY)
            send([below(source, height: 700)])
            settle()
            try checkUnder(3, height: 700, "\(end.isEmpty) \(wraps)")
            XCTAssertGreaterThanOrEqual(tv.frame.height, views[0].frame.maxY, "it can be scrolled to the end")
            select(0)
            send([below(source)])
            settle()
            XCTAssertLessThan(tv.frame.height, 500, "the room goes with the view")
            send([])
            settle()
        }
    }

    /// The room under the last line goes with the view in every way that the view can go. The text is longer than the window.
    func testNoRoomIsLeftUnderTheText() throws {
        let start = String(repeating: "line\n", count: 200), all = start + "```\nx\ny\nz\n```"
        let source = NSRange(location: (start as NSString).length, length: ((all as NSString).length - (start as NSString).length))
        let ways: [(String, () -> Void)] = [
            ("no layer", { self.send([]) }),
            ("the caret goes up", { self.select(source.location - 3) }),
            ("the caret goes far up", { self.select(0); self.tv.scrollRangeToVisible(NSRange(location: 0, length: 0)) }),
            ("no block", { self.select(source.location, source.length); self.type("") }),
        ]
        for (name, leave) in ways {
            open(all, caret: NSMaxRange(source) - 5)
            tv.scrollRangeToVisible(tv.selectedRange())
            send([below(source, height: 700)])
            settle()
            XCTAssertGreaterThanOrEqual(tv.frame.height, try XCTUnwrap(views.first).frame.maxY, name)
            leave()
            settle()
            let height = tv.frame.height, manager = try XCTUnwrap(tv.textLayoutManager)
            manager.ensureLayout(for: manager.documentRange)
            let used = manager.usageBoundsForTextContainer.maxY + 2 * tv.textContainerInset.height
            XCTAssertEqual(height, used, accuracy: 1, name)
        }
    }

    /// Esc goes from any line of the source to the line after the view.
    func testEscapeLeavesTheSource() throws {
        open("a\n```\nx\n```\nb", caret: 6)
        send([below(source)])
        settle()
        doc.undoManager.beginUndoGrouping()
        tv.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        send([below(NSRange(location: 2, length: 10), height: 90)])
        settle()
        XCTAssertTrue(tv.hasMarkedText(), "a new height does not end the composition")
        try checkUnder(3, height: 90)
        XCTAssertFalse(tv.leaveSource(#selector(NSResponder.cancelOperation(_:))), "Esc is of the input method")
        tv.setMarkedText("", selectedRange: NSRange(), replacementRange: NSRange(location: NSNotFound, length: 0))
        tv.unmarkText()
        doc.undoManager.endUndoGrouping()
        settle()
        send([below(source)])
        // Extra carets go first.
        tv.setSelections([NSRange(location: 6, length: 0), NSRange(location: 7, length: 0)])
        settle()
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(tv.hasMultiSelection)
        XCTAssertLessThan(tv.selectedRange().location, 11)
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 12, length: 0))
        XCTAssertEqual(tv.string, "a\n```\nx\n```\nb")
        // The ordinary ↓ goes over the view.
        select(8)
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 12, length: 0))
    }

    /// The same as under a table (FR-T6).
    func testLeavingTheLastLineAddsAnEmptyOne() throws {
        for (key, caret) in [(#selector(NSResponder.cancelOperation(_:)), 6), (#selector(NSResponder.moveDown(_:)), 9), (#selector(NSResponder.moveDown(_:)), 11)] {
            open("a\n```\nx\n```", caret: caret)
            send([below(source)])
            settle()
            grouped { press(key) }
            XCTAssertEqual(tv.string, "a\n```\nx\n```\n")
            XCTAssertEqual(tv.selectedRange(), NSRange(location: 12, length: 0))
            tv.undoManager?.undo()
            settle()
            XCTAssertEqual(tv.string, "a\n```\nx\n```")
            send([])
            settle()
        }
        // Not from the line before.
        open("a\n```\nx\n```", caret: 6)
        send([below(source)])
        settle()
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(tv.string, "a\n```\nx\n```")
        XCTAssertEqual(tv.selectedRange().location, 8)
        tv.isEditable = false
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(tv.string, "a\n```\nx\n```")
    }

    /// The row of the caret stays on the screen when the view goes under the source and when it grows.
    func testTheRowOfTheCaretStaysOnTheScreen() throws {
        let filler = (0..<40).map { "line \($0)" }.joined(separator: "\n"), code = "```\nx\ny\n```"
        open(filler + "\n" + code + "\n" + filler)
        let source = tv.text.range(of: code)
        send([below(source, height: 200)])
        settle()
        let after = NSMaxRange(source) + 1
        select(after)
        tv.scrollRangeToVisible(tv.selectedRange())
        settle()
        func isCaretSeen(_ step: String) throws {
            let caret = try XCTUnwrap(tv.caretRect(at: tv.selectedRange().location), step)
            XCTAssertTrue(tv.visibleRect.insetBy(dx: 0, dy: -1).contains(NSRect(x: 5, y: caret.minY, width: 1, height: caret.height)), "\(step): \(caret), \(tv.visibleRect)")
        }
        press(#selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(tv.selectedRange().location, NSMaxRange(source))
        try isCaretSeen("in")
        for height: Float in [300, 40, 380] {
            let y = try XCTUnwrap(tv.caretRect(at: tv.selectedRange().location)).minY - tv.visibleRect.minY
            send([below(source, height: height)])
            settle()
            try isCaretSeen("\(height)")
            XCTAssertEqual(try XCTUnwrap(tv.caretRect(at: tv.selectedRange().location)).minY - tv.visibleRect.minY, y, accuracy: 1)
        }
        for i in 0..<4 { press(#selector(NSResponder.moveUp(_:))); try isCaretSeen("up \(i)") }
        XCTAssertLessThan(tv.selectedRange().location, source.location)
        for i in 0..<5 { press(#selector(NSResponder.moveDown(_:))); try isCaretSeen("down \(i)") }
        XCTAssertGreaterThanOrEqual(tv.selectedRange().location, after)
    }

    /// Images above the screen are loaded, before or after it was scrolled, and then the one in its first row: that row
    /// stays where it is.
    func testLoadedImagesAboveDoNotMoveTheScreen() throws {
        let count = 30, first = 15
        for (before, after) in [([], [0, 1, first, first + 1, 2, first + 2]), ([1, 0], [first, first + 1])] as [([Int], [Int])] {
            make("x\n\n" + (0..<count).map { "image \($0)." }.joined(separator: "\n\n") + "\n\nend")
            var heights = [Float](repeating: 44, count: count)
            func show() { set((0..<count).map { widget(id: UInt64($0 + 1), .custom, range("image \($0)."), height: heights[$0]) }) }
            show()
            for loaded in before {
                heights[loaded] = 500
                show()
            }
            let start = range("image \(first).").location
            editor.scrollRow(at: start, by: 20)
            settle()
            func top() throws -> CGFloat { try XCTUnwrap(tv.visibleRows().first { $0.range.location == start }, "it left the screen").minY - tv.visibleRect.minY }
            let y = try top()
            for loaded in after {
                heights[loaded] = 500
                show()
                XCTAssertEqual(try top(), y, accuracy: 1, "after image \(loaded), before: \(before)")
            }
        }
    }

    /// Only widgets on the screen get a view, and it stays when they are scrolled away.
    func testViewIsMadeWhenTheWidgetIsShown() {
        open((0..<300).map { "line \($0)" }.joined(separator: "\n"))
        let far = editor.lineIndex.contentRange(ofLine: 250)
        send([raw(ZN_WIDGET_CUSTOM, far, id: 1)])
        settle()
        XCTAssertEqual(log("make"), [])
        editor.scrollRow(at: far.location, by: 0)
        settle()
        XCTAssertEqual(log("make"), ["make1"])
        editor.scroll(toY: 0)
        settle()
        editor.scrollRow(at: far.location, by: 0)
        settle()
        XCTAssertEqual(log("make", "release"), ["make1"])
        XCTAssertEqual(views.filter { !$0.isHidden }.count, 1)
    }

    /// The plugin hears of every view before its `deinit`.
    func testViewsAreReleasedBeforeDeinit() {
        open("a")
        send([raw(ZN_WIDGET_CUSTOM, NSRange(location: 0, length: 1), id: 1)])
        settle()
        XCTAssertEqual(views.count, 1)
        let read = symbol("fixture_log", as: (@convention(c) () -> UnsafePointer<CChar>).self)
        runtime.disable(id)
        settle()
        let after = String(cString: read()).split(separator: " ").filter { ["release", "deinit"].contains($0) }
        XCTAssertEqual(after, ["release", "deinit"])
        XCTAssertEqual(views.count, 0)
    }

    // MARK: Commands of lists

    /// The Markdown preview: a check box by its range, wherever the user is.
    func testToggleDoneByRangeKeepsTheSelectionAndTheScroll() {
        open((0..<300).map { "- [ ] item \($0)" }.joined(separator: "\n"))
        editor.scrollRow(at: editor.lineIndex.start(ofLine: 200), by: 0)
        settle()
        select(editor.lineIndex.start(ofLine: 205), 4)
        let top = tv.visibleRect.minY, revision = doc.revision, selection = tv.selectedRange()
        clearLog()
        grouped { XCTAssertEqual(run("list.toggle_done", NSRange(location: 2, length: 3)), ok) }
        XCTAssertTrue(tv.string.hasPrefix("- [x] item 0\n"), "at once")
        XCTAssertEqual(doc.revision, revision + 1)
        settle()
        XCTAssertEqual(tv.selectedRange(), selection)
        XCTAssertEqual(tv.visibleRect.minY, top)
        XCTAssertEqual(log("ev\(ZN_EV_TEXT_CHANGED.rawValue)").count, 1)
        doc.undoManager.undo()
        XCTAssertTrue(tv.string.hasPrefix("- [ ] item 0\n"), "one step")
    }

    func testTargetWithAnOldRevisionChangesNothing() {
        open("- [ ] a", caret: 7)
        type("b")
        let text = tv.string
        clearLog()
        XCTAssertEqual(run("list.toggle_done", NSRange(location: 2, length: 3), revision: doc.revision - 1), ZnStatus(ZN_ERR_STALE_REV))
        XCTAssertEqual(run("list.toggle_done", NSRange(location: 2, length: 300)), ZnStatus(ZN_ERR_OUT_OF_RANGE))
        XCTAssertEqual(run("list.unknown"), ZnStatus(ZN_ERR_NOT_FOUND))
        XCTAssertEqual(tv.string, text)
        XCTAssertEqual(log("ev\(ZN_EV_TEXT_CHANGED.rawValue)"), [])
        XCTAssertEqual(run("list.toggle_done", revision: doc.revision - 1), ok, "the current selection needs no revision")
        XCTAssertEqual(tv.string, "- [x] ab")
    }

    func testListCommandsOnLinesOfTheTarget() {
        open("a\nb\nc\nd", caret: 7)
        select(4, 3)
        for (command, text) in [("list.bulleted", "a\n- b\n- c\nd"), ("list.numbered", "a\n1. b\n2. c\nd"), ("list.checklist", "a\n- [ ] b\n- [ ] c\nd")] {
            grouped { XCTAssertEqual(run(command, NSUnionRange(range("b"), range("c"))), ok) }
            XCTAssertEqual(tv.string, text)
            let r = tv.selectedRange()
            XCTAssertEqual(tv.text.substring(with: NSRange(location: NSMaxRange(r) - 3, length: 3)), "c\nd", "the selection moves with its text")
        }
    }

    /// A tab that was never shown, on its restored selection.
    func testCommandInATabWithoutAnEditor() {
        _ = NSApplication.shared
        doc = Document(text: "a\nb")
        doc.restoredSelection = NSRange(location: 2, length: 0)
        attach()
        XCTAssertEqual(run("list.bulleted"), ok)
        XCTAssertEqual(doc.text, "a\n- b")
    }

    /// Accepted, then cancelled: the text stays and nobody is told of a change.
    func testCancelledCommandGivesNoEvent() {
        let text = String(repeating: String(repeating: "word ", count: 20) + "\n", count: 11_000)
        open(text)
        let all = NSRange(location: 0, length: tv.text.length)
        XCTAssertEqual(run("list.bulleted", all), ok)
        MainActor.assumeIsolated { TextCommandRunner.shared(for: doc).cancel() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(tv.text.length, all.length)
        XCTAssertEqual(log("ev\(ZN_EV_TEXT_CHANGED.rawValue)", "ev\(ZN_EV_HOST_COMMAND_DONE.rawValue)"), [])
    }

    // MARK: 12. file.save

    private func openTab(_ url: URL?) throws -> MainWindowController {
        let wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 600, height: 400))
        let document: Document
        if let url {
            document = Document(text: "", fileURL: url)
            document.apply(try TextCodec.decode(Data(contentsOf: url)), initialLoad: true)
            document.fingerprint = FileFingerprint.of(url)
        } else {
            document = app.makeUntitledDocument(text: "")
        }
        Self.keepAlive.append(contentsOf: [wc, document])
        wc.addDocument(document)
        wc.showWindow(nil)
        doc = document
        editor = document.editor
        doc.undoManager.groupsByEvent = false
        clearLog()
        return wc
    }

    private func pump() { for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }

    func testSaveWritesTheFileAndTellsOnce() throws {
        let url = support.appendingPathComponent("note.txt")
        try Data("a".utf8).write(to: url)
        _ = try openTab(url)
        grouped { tv.insertText("b", replacementRange: NSRange(location: 1, length: 0)) }
        XCTAssertEqual(run("file.save"), ok)
        XCTAssertEqual(log("file.save"), [], "after the call, not inside it")
        pump()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "ab")
        XCTAssertEqual(log("file.save"), ["file.save=1"])
        XCTAssertFalse(doc.isDirty)
    }

    func testSaveOfAnUntitledTabAsksForThePlace() throws {
        _ = try openTab(nil)
        grouped { tv.insertText("ab", replacementRange: NSRange(location: 0, length: 0)) }
        var asked = 0, answer: URL?
        app.chooseSavePlace = { _, _, _, _, done in asked += 1; done(answer) }
        XCTAssertEqual(run("file.save"), ok)
        pump()
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(log("file.save"), ["file.save=0"], "cancelled")
        XCTAssertTrue(doc.isUntitled)
        answer = support.appendingPathComponent("new.txt")
        XCTAssertEqual(run("file.save"), ok)
        pump()
        XCTAssertEqual(asked, 2)
        XCTAssertEqual(log("file.save"), ["file.save=0", "file.save=1"])
        XCTAssertEqual(try String(contentsOf: answer!, encoding: .utf8), "ab")
    }

    /// Criterion 16: what is written is what was read, with decorations on every line.
    func testSaveWithDecorationsIsByteForByteTheSame() throws {
        let url = support.appendingPathComponent("bytes.md"), bytes = Data([0xEF, 0xBB, 0xBF] + "**ф**\r\n- [ ] x\r\n😀".utf8)
        try bytes.write(to: url)
        _ = try openTab(url)
        XCTAssertEqual(send([raw(ZN_DECO_HIDE, range("**")), raw(ZN_WIDGET_CHECKBOX, range("[ ]"), id: 1), raw(ZN_DECO_STYLE, range("😀"))]), ok)
        pump()
        XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(run("file.save"), ok)
        pump()
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(log("file.save"), ["file.save=1"])
    }

    // MARK: 11. The chosen option of a dropdown

    func testToolbarShowsTheChosenOption() throws {
        let bar = PluginToolbarView(frame: NSRect(x: 0, y: 0, width: 400, height: 30))
        var item = PluginToolbarItem(pluginID: id, kind: .dropdown, state: 0, id: "h", title: "Heading", symbol: "", commandID: "h", options: ["H1", "H2", "H1"])
        bar.update([item])
        let button = try XCTUnwrap(bar.subviews.first as? NSPopUpButton)
        XCTAssertEqual(button.indexOfSelectedItem, -1)
        XCTAssertEqual((button.cell as? NSPopUpButtonCell)?.menuItem?.title, "Heading", "nothing is chosen")
        item.state = 2 << UInt32(ZN_TB_STATE_SELECTED_SHIFT)
        bar.update([item])
        XCTAssertEqual((bar.subviews.first as? NSPopUpButton)?.titleOfSelectedItem, "H2")
        // The choice of the user goes to the plugin, which decides what is shown.
        var chosen: [Int?] = []
        bar.onRun = { chosen.append($1) }
        let shown = try XCTUnwrap(bar.subviews.first as? NSPopUpButton)
        shown.selectItem(at: 2)
        shown.sendAction(shown.action, to: shown.target)
        XCTAssertEqual(chosen, [2])
        XCTAssertEqual(shown.indexOfSelectedItem, 1)
        item.state = 9 << UInt32(ZN_TB_STATE_SELECTED_SHIFT)
        bar.update([item])
        XCTAssertEqual((bar.subviews.first as? NSPopUpButton)?.indexOfSelectedItem, -1, "there is no such option")
    }

    /// `ZN_TB_STATE_TITLE_ONLY`: a list of actions is as wide as its name, and its menu is as wide as the longest option.
    func testListWithOnlyItsTitle() throws {
        let long = "An option that is much longer than the name", flag = UInt32(ZN_TB_STATE_TITLE_ONLY)
        let bar = PluginToolbarView(frame: NSRect(x: 0, y: 0, width: 800, height: 30))
        func list(_ state: UInt32, _ options: [String]) throws -> NSPopUpButton {
            bar.update([PluginToolbarItem(pluginID: id, kind: .dropdown, state: state, id: "d", title: "Diagram", symbol: "", commandID: "d", options: options)])
            bar.layoutSubtreeIfNeeded()
            return try XCTUnwrap(bar.button("d") as? NSPopUpButton)
        }
        func drawn(_ list: NSPopUpButton) -> String? { (list.cell as? NSPopUpButtonCell)?.menuItem?.title }
        let name = try list(0, ["Diagram"]).frame.width
        let wide = try list(0, [long, "b"]).frame.width
        XCTAssertGreaterThan(wide, name + 50)
        // Only the flag changes.
        let short = try list(flag, [long, "b"])
        XCTAssertEqual(short.frame.width, name)
        XCTAssertEqual(drawn(short), "Diagram")
        XCTAssertEqual(short.itemTitles, [long, "b"])
        let menu = try XCTUnwrap(short.menu)
        let font: NSFont = try XCTUnwrap(menu.font)
        let text = (long as NSString).size(withAttributes: [.font: font]).width
        XCTAssertGreaterThanOrEqual(menu.size.width, text, "the whole option is seen in the menu")
        // A chosen option is not shown, and does not make a new button.
        let chosen = try list(flag | 1 << UInt32(ZN_TB_STATE_SELECTED_SHIFT), [long, "b"])
        XCTAssertTrue(chosen === short)
        XCTAssertEqual(chosen.frame.width, name)
        XCTAssertEqual(drawn(chosen), "Diagram")
        XCTAssertNil(bar.items[0].selectedOption)
        var run: [Int?] = []
        bar.onRun = { run.append($1) }
        chosen.selectItem(at: 1)
        chosen.sendAction(chosen.action, to: chosen.target)
        XCTAssertEqual(run, [1])
        XCTAssertEqual(drawn(chosen), "Diagram")
        XCTAssertEqual(try list(0, [long, "b"]).frame.width, wide)
    }
}
