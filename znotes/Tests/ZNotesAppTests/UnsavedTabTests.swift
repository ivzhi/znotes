import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// The red dot of a tab with unsaved changes.
final class UnsavedTabTests: XCTestCase {
    /// Window controllers hold their app `unowned` and AppKit still notifies closed windows later: apps outlive the test.
    private static var keepAlive: [Any] = []
    private var support: URL!
    private var app: AppController!
    private var wc: MainWindowController!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-unsaved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        Self.keepAlive.append(contentsOf: [app!, wc!])
    }

    override func tearDown() {
        for w in app.windowControllers { w.window?.close() }
        unsetenv("ZNOTES_SUPPORT_DIR")
        unsetenv("ZNOTES_TEST_ALERT_ANSWER")
        try? FileManager.default.removeItem(at: support)
        super.tearDown()
    }

    @discardableResult
    private func add(_ doc: Document) -> Document {
        Self.keepAlive.append(doc)
        wc.addDocument(doc)
        return doc
    }

    private var tabs: [TabItemView] {
        wc.window?.contentView?.layoutSubtreeIfNeeded()
        wc.tabBar.layoutSubtreeIfNeeded()
        return wc.tabBar.subviews.compactMap { $0 as? TabItemView }.sorted { $0.index < $1.index }
    }

    private func pointer(_ entered: Bool, _ tab: TabItemView) throws {
        let e = try XCTUnwrap(NSEvent.enterExitEvent(with: entered ? .mouseEntered : .mouseExited, location: .zero, modifierFlags: [], timestamp: 0,
                                                     windowNumber: wc.window!.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        entered ? tab.mouseEntered(with: e) : tab.mouseExited(with: e)
    }

    /// What the strip and the tab draw: the center of the dot's place and the tab beside it. Straight into an sRGB bitmap:
    /// AppKit's own copy of a view goes through another color space and gives other numbers.
    private func drawn(_ tab: TabItemView) throws -> (dot: HexColor, background: HexColor) {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(tab.bounds.width) * 2, height: Int(tab.bounds.height) * 2, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.translateBy(x: 0, y: CGFloat(ctx.height))
        ctx.scaleBy(x: 2, y: -2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        tab.effectiveAppearance.performAsCurrentDrawingAppearance {
            wc.tabBar.draw(wc.tabBar.bounds)
            tab.draw(tab.bounds)
        }
        NSGraphicsContext.restoreGraphicsState()
        let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        func color(_ x: CGFloat, _ y: CGFloat) -> HexColor {
            let p = bytes + Int(y * 2) * ctx.bytesPerRow + Int(x * 2) * 4
            return HexColor(rgb: UInt32(p[0]) << 16 | UInt32(p[1]) << 8 | UInt32(p[2]))
        }
        return (color(tab.dotRect.midX, tab.dotRect.midY), color(tab.dotRect.midX, tab.dotRect.maxY + 4))
    }

    private func showsDot(_ tab: TabItemView) throws -> Bool {
        let c = try drawn(tab)
        return c.dot.contrast(with: c.background) >= 3
    }

    func testDotFollowsTheUnsavedState() throws {
        let file = support.appendingPathComponent("note.txt")
        try Data("text".utf8).write(to: file)
        let untitled = add(app.makeUntitledDocument(text: ""))
        let saved = add(Document(text: "text", fileURL: file))
        XCTAssertEqual(try tabs.map(showsDot), [false, false])

        saved.editor!.textView.insertText("new ", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(try tabs.map(showsDot), [false, true], "right after the edit")
        wc.activate(0)
        XCTAssertEqual(try tabs.map(showsDot), [false, true], "a tab in the background")
        untitled.editor!.textView.insertText("a", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(try tabs.map(showsDot), [true, true])
        untitled.editor!.textView.insertText("", replacementRange: NSRange(location: 0, length: 1))
        XCTAssertEqual(try tabs.map(showsDot), [false, true], "an untitled tab without text has nothing to save")

        let done = expectation(description: "saved")
        app.save(saved, in: wc) { ok in XCTAssertTrue(ok); done.fulfill() }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(try tabs.map(showsDot), [false, false], "saved")
    }

    func testDotStaysUnderThePointerAndCloseIsOnTheRight() throws {
        for i in 0..<2 { add(Document(text: "x", fileURL: support.appendingPathComponent("\(i).txt"), isDirty: i == 0)) }
        let tab = tabs[0]
        XCTAssertTrue(tab.closeButton.isHidden, "not active and no pointer: only the dot")
        try pointer(true, tab)
        XCTAssertTrue(try showsDot(tab))
        XCTAssertFalse(tab.closeButton.isHidden)
        XCTAssertGreaterThan(tab.closeButton.frame.minX, tab.label.frame.maxX)
        try pointer(false, tab)
        XCTAssertTrue(try showsDot(tab))
        XCTAssertTrue(tab.closeButton.isHidden)

        let clean = tabs[1]
        clean.closeButton.performClick(nil)
        XCTAssertEqual(wc.documents.count, 1, "× closes the tab")
    }

    func testContrastInBothThemesAndOnAnyBackground() throws {
        for i in 0..<2 { add(Document(text: "x", fileURL: support.appendingPathComponent("\(i).txt"), isDirty: true)) }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            wc.window?.appearance = NSAppearance(named: name)
            for hovered in [false, true] {
                for (i, tab) in tabs.enumerated() {
                    try pointer(hovered, tab)
                    let c = try drawn(tab)
                    XCTAssertGreaterThanOrEqual(c.dot.contrast(with: c.background), 3, "\(name.rawValue), tab \(i), hovered \(hovered): \(c)")
                    XCTAssertGreaterThan(Int(c.dot.red), Int(c.dot.green) + 80, "red: \(c)")
                }
            }
        }
        // The user chooses the background of the active tab.
        for rgb: UInt32 in [0xFF0000, 0xFF3B30, 0x808080, 0xC04040, 0x00FF00, 0xFDF6E3] {
            wc.tabBar.activeTabColor = NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
            let c = try drawn(tabs[1])
            XCTAssertGreaterThanOrEqual(c.dot.contrast(with: c.background), 3, "\(String(format: "%06X", rgb)): \(c.dot.string) on \(c.background.string), meant \(TabItemView.dotColor(on: wc.tabBar.activeTabColor))")
        }
    }

    func testNarrowTabKeepsTheTitleBetweenTheDotAndClose() throws {
        for i in 0..<14 { add(Document(text: "x", fileURL: support.appendingPathComponent("a very long file name \(i).txt"))) }
        let before = tabs.map(\.frame), title = tabs[13].label.frame
        XCTAssertLessThanOrEqual(before[0].width, 70)
        wc.activeDocument?.isDirty = true
        XCTAssertEqual(tabs.map(\.frame), before, "the width does not jump")
        let tab = tabs[13]
        XCTAssertTrue(tab.dirty)
        XCTAssertEqual(tab.label.frame, title, "neither does the title")
        XCTAssertGreaterThan(title.width, 20)
        XCTAssertGreaterThanOrEqual(title.minX, tab.dotRect.maxX)
        XCTAssertLessThanOrEqual(title.maxX, tab.closeButton.frame.minX)
    }

    func testToolTipAndVoiceOverSayUnsaved() throws {
        let file = support.appendingPathComponent("note.txt"), unsaved = L("Не сохранено", "Unsaved")
        let doc = add(Document(text: "x", fileURL: file, isDirty: true))
        let tab = tabs[0]
        XCTAssertEqual(tab.toolTip, file.path + "\n" + unsaved)
        XCTAssertEqual(tab.accessibilityLabel(), "note.txt, " + unsaved)
        XCTAssertTrue(tab.isAccessibilityElement())
        doc.isDirty = false
        XCTAssertEqual(tab.toolTip, file.path)
        XCTAssertEqual(tab.accessibilityLabel(), "note.txt")
        let inside = tab.accessibilityChildren() ?? []
        XCTAssertEqual(inside.count, 1, "the title is not read twice: \(inside)")
        XCTAssertEqual((inside.first as? NSAccessibilityProtocol)?.accessibilityLabel(), L("Закрыть", "Close"), "× is reachable")
    }

    // MARK: Closing

    /// Types a text into the tab and, with `erased`, deletes all of it.
    @discardableResult
    private func addEdited(_ doc: Document, erased: Bool) -> Document {
        add(doc)
        let view = doc.editor!.textView
        view.insertText("abc", replacementRange: NSRange(location: 0, length: 0))
        if erased { view.insertText("", replacementRange: NSRange(location: 0, length: (view.string as NSString).length)) }
        XCTAssertTrue(doc.isDirty)
        XCTAssertEqual(doc.text.isEmpty, erased)
        return doc
    }

    private func file(_ name: String) throws -> Document {
        let url = support.appendingPathComponent(name)
        try Data("text".utf8).write(to: url)
        return Document(text: "text", fileURL: url)
    }

    private func chooseInTabMenu(_ title: String, at index: Int) throws {
        let menu = try XCTUnwrap(wc.tabBar(wc.tabBar, menuFor: index))
        menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
    }

    /// Runs `close` and returns how many times it asked about saving. Every question is answered with "Cancel".
    private func questions(untilOnly left: [Document], _ close: () throws -> Void) rethrows -> Int {
        setenv("ZNOTES_TEST_ALERT_ANSWER", "second", 1)
        let before = Alerts.shown.count
        try close()
        let deadline = Date().addingTimeInterval(2)
        while wc.documents.map(\.id) != left.map(\.id), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05)) // the answers come later
        XCTAssertEqual(wc.documents.map(\.displayName), left.map(\.displayName))
        return Alerts.shown[before...].filter { $0 == "closeUnsavedTab" }.count
    }

    func testErasedUntitledTabClosesWithoutAQuestion() throws {
        let keep = add(app.makeUntitledDocument())
        addEdited(app.makeUntitledDocument(), erased: true)
        XCTAssertEqual(questions(untilOnly: [keep]) { tabs[1].closeButton.performClick(nil) }, 0, "×")
        addEdited(app.makeUntitledDocument(), erased: true)
        XCTAssertEqual(questions(untilOnly: [keep]) { wc.closeTab(nil) }, 0, "⌘W")
        for _ in 0..<2 { addEdited(app.makeUntitledDocument(), erased: true) }
        XCTAssertEqual(try questions(untilOnly: [keep]) { try chooseInTabMenu(L("Закрыть другие", "Close Others"), at: 0) }, 0)
        for _ in 0..<2 { addEdited(app.makeUntitledDocument(), erased: true) }
        XCTAssertEqual(try questions(untilOnly: [keep]) { try chooseInTabMenu(L("Закрыть справа", "Close Tabs to the Right"), at: 0) }, 0)
    }

    func testTabsWithSomethingToSaveStillAsk() throws {
        let keep = add(app.makeUntitledDocument())
        let text = addEdited(app.makeUntitledDocument(), erased: false)
        let erasedFile = addEdited(try file("erased.txt"), erased: true)
        let all = [keep, text, erasedFile]
        for i in 1...2 {
            XCTAssertEqual(questions(untilOnly: all) { tabs[i].closeButton.performClick(nil) }, 1, "×, tab \(i)")
            wc.activate(i)
            XCTAssertEqual(questions(untilOnly: all) { wc.closeTab(nil) }, 1, "⌘W, tab \(i)")
        }
        // Between them, an erased untitled tab goes away and does not stop the rest.
        for title in [L("Закрыть другие", "Close Others"), L("Закрыть справа", "Close Tabs to the Right")] {
            addEdited(app.makeUntitledDocument(), erased: true)
            XCTAssertEqual(try questions(untilOnly: all) { try chooseInTabMenu(title, at: 0) }, 2, title)
        }
    }

    func testUntitledTabWithATextNobodyEditedClosesWithoutAQuestion() {
        let keep = add(app.makeUntitledDocument())
        add(app.makeUntitledDocument(text: "keyboard shortcuts"))
        XCTAssertEqual(questions(untilOnly: [keep]) { wc.closeTab(nil) }, 0)
    }
}
