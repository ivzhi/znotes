import AppKit
import SwiftTerm
import XCTest
@testable import ZNotesCore
@testable import ZNotesTerminal

/// Real clicks on links in a terminal view whose window is never shown. Nothing is opened: the view only reports.
final class ConsoleLinkTests: XCTestCase {
    private var window: NSWindow!
    private var view: ZConsoleView!
    private var links: [TerminalLink?] = []

    override func setUp() {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 600, height: 200)
        window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        view = ZConsoleView(frame: frame, font: .monospacedSystemFont(ofSize: 13, weight: .regular), options: TerminalOptions())
        window.contentView?.addSubview(view)
        links = []
        view.onOpenLink = { [weak self] in self?.links.append($0) }
    }

    override func tearDown() { window.close() }

    /// Clicks a character in the middle of the first word of the first row.
    private func click(_ flags: NSEvent.ModifierFlags) throws {
        let place = view.convert(NSPoint(x: 40, y: view.bounds.height - 6), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: place, modifierFlags: flags, timestamp: 0,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                         clickCount: 1, pressure: 1))
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
    }

    private func feedLink(_ target: String, text: String) { view.feed(text: "\u{1b}]8;;\(target)\u{1b}\\\(text)\u{1b}]8;;\u{1b}\\") }

    func testTheTargetOfALinkCountsAndNotItsText() throws {
        feedLink("file:///tmp/x.command", text: "https://a.example")
        try click(.command)
        XCTAssertEqual(links, [.file(["/tmp/x.command"])])
    }

    func testWebLinkIsOpened() throws {
        feedLink("https://b.example/page", text: "a page to read")
        try click(.command)
        XCTAssertEqual(links, [.open(URL(string: "https://b.example/page")!)])
    }

    func testWebAddressInPlainTextIsOpened() throws {
        view.feed(text: "https://a.example/page and more")
        try click(.command)
        XCTAssertEqual(links, [.open(URL(string: "https://a.example/page")!)])
    }

    func testPathInPlainTextIsAFile() throws {
        view.feed(text: "/tmp/folder/file.swift:12:4 error")
        try click(.command)
        XCTAssertEqual(links, [.file(["/tmp/folder/file.swift:12:4", "/tmp/folder/file.swift"])])
    }

    func testLinkThatIsNotOpenedIsReportedToo() throws {
        feedLink("file://server/a", text: "https://a.example")
        try click(.command)
        XCTAssertEqual(links, [nil])
    }

    func testClickWithoutCommandDoesNothing() throws {
        feedLink("https://b.example", text: "https://a.example")
        try click([])
        XCTAssertEqual(links, [])
    }

    func testPanelPassesLinksOn() throws {
        var settings = TerminalSettings()
        settings.shell = "/no/such/shell" // no process is needed
        let panel = ConsolePanelController(context: ConsoleContext(
            settings: settings, editorFontName: nil, editorFontSize: 13, restored: nil,
            defaultCwd: { "/" }, appVersion: "0", localeIdentifier: "en_US"))
        defer { panel.terminateAll() }
        panel.onOpenLink = { [weak self] in self?.links.append($0) }
        panel.startIfNeeded()
        let tab = try XCTUnwrap(panel.root.subviews.compactMap { $0 as? ZConsoleView }.first)
        tab.terminalDelegate?.requestOpenLink(source: tab, link: "ssh://h", params: [:])
        XCTAssertEqual(links, [.ask(URL(string: "ssh://h")!)])
    }
}
