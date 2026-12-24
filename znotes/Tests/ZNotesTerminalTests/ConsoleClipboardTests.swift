import AppKit
import SwiftTerm
import XCTest
@testable import ZNotesCore
@testable import ZNotesTerminal

/// Records what the terminal sends to its program.
private final class RecordingConsoleView: ZConsoleView {
    var sent: [UInt8] = []
    override func send(source: TerminalView, data: ArraySlice<UInt8>) { sent += data }
}

/// Paste and clipboard sequences of the terminal view. Only private pasteboards are used.
final class ConsoleClipboardTests: XCTestCase {
    private var view: RecordingConsoleView!
    private var pasteboard: NSPasteboard!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        view = RecordingConsoleView(frame: NSRect(x: 0, y: 0, width: 600, height: 200),
                                    font: .monospacedSystemFont(ofSize: 13, weight: .regular), options: TerminalOptions())
        pasteboard = NSPasteboard(name: NSPasteboard.Name("znotes-test-\(UUID().uuidString)"))
        view.pasteboard = pasteboard
        put("kept")
        // Without its own delegate the view would work with the system clipboard: do not run a test then.
        _ = try XCTUnwrap(view.terminalDelegate as? ConsoleViewDelegate)
    }

    override func tearDown() { pasteboard.releaseGlobally() }

    private func put(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func pasted(_ text: String, bracketed: Bool) -> String {
        view.feed(text: bracketed ? "\u{1b}[?2004h" : "\u{1b}[?2004l")
        put(text)
        view.sent = []
        view.paste(self)
        return String(decoding: view.sent, as: UTF8.self)
    }

    func testClipboardQueryGetsNoAnswer() {
        for allowed in [false, true] {
            view.allowClipboardWrite = allowed
            view.sent = []
            view.feed(text: "\u{1b}]52;c;?\u{07}")
            XCTAssertEqual(view.sent, [], "allowClipboardWrite = \(allowed)")
        }
        view.feed(text: "\u{1b}[c") // control: other queries are answered
        XCTAssertFalse(view.sent.isEmpty)
    }

    func testClipboardWriteNeedsTheSetting() {
        let write = "\u{1b}]52;c;\(Data("from program".utf8).base64EncodedString())\u{07}"
        view.feed(text: write)
        XCTAssertEqual(pasteboard.string(forType: .string), "kept")
        view.allowClipboardWrite = true
        view.feed(text: write)
        XCTAssertEqual(pasteboard.string(forType: .string), "from program")
    }

    func testPasteDropsControlCharactersAndMarkers() {
        let cases = [
            ("a\u{1b}[200~b\u{1b}[201~c", "abc"),
            ("a\u{1b}[20\u{1b}[201~1~b", "a[201~b"), // a marker put together by removing another one
            ("a\u{03}b\u{7f}c\u{9b}d\u{00}e\u{1b}f", "abcdef"),
        ]
        for (input, want) in cases {
            XCTAssertEqual(pasted(input, bracketed: false), want)
            XCTAssertEqual(pasted(input, bracketed: true), "\u{1b}[200~" + want + "\u{1b}[201~")
        }
    }

    func testPasteKeepsOrdinaryText() {
        let text = "one\ttwo\nthree\r\nпривет 👨‍👩‍👧 🇷🇺 é"
        XCTAssertEqual(Array(pasted(text, bracketed: false).utf8), Array(text.utf8))
        XCTAssertEqual(Array(pasted(text, bracketed: true).utf8), Array("\u{1b}[200~\(text)\u{1b}[201~".utf8))
    }

    func testPasteWithNothingToSendSendsNothing() {
        XCTAssertEqual(pasted("\u{1b}\u{03}", bracketed: true), "")
        pasteboard.clearContents()
        view.paste(self)
        XCTAssertEqual(view.sent, [])
    }

    func testTitleStillReachesTheSession() {
        let session = ConsoleSession(cwd: "/", settings: TerminalSettings(), font: .monospacedSystemFont(ofSize: 13, weight: .regular))
        defer { ConsoleRegistry.shared.remove(session) }
        session.view.feed(text: "\u{1b}]0;hello\u{07}")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(session.oscTitle, "hello")
    }

    /// A real tab: the setting follows `applySettings`, and a new view size still reaches the PTY.
    func testOpenTabFollowsSettingsAndSize() throws {
        var settings = TerminalSettings()
        settings.shell = "/bin/cat"
        settings.shellArgs = ["-u"]
        func context() -> ConsoleContext {
            ConsoleContext(settings: settings, editorFontName: nil, editorFontSize: 13, restored: nil,
                           defaultCwd: { "/" }, appVersion: "0", localeIdentifier: "en_US")
        }
        let panel = ConsolePanelController(context: context())
        defer { panel.terminateAll() }
        panel.startIfNeeded()
        let tab = try XCTUnwrap(panel.root.subviews.compactMap { $0 as? ZConsoleView }.first)
        XCTAssertFalse(tab.allowClipboardWrite)
        settings.allowClipboardWrite = true
        panel.applySettings(context())
        XCTAssertTrue(tab.allowClipboardWrite)

        tab.setFrameSize(NSSize(width: 900, height: 500))
        var size = winsize()
        XCTAssertEqual(ioctl(tab.process.childfd, TIOCGWINSZ, &size), 0)
        XCTAssertEqual(Int(size.ws_col), tab.getTerminal().cols)
        XCTAssertEqual(Int(size.ws_row), tab.getTerminal().rows)
    }
}
