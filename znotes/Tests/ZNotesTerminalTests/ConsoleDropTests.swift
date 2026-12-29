import AppKit
import SwiftTerm
import XCTest
@testable import ZNotesCore
@testable import ZNotesTerminal

/// A drag over the terminal whose pasteboard holds `fileURL` items, as Finder's does.
private final class Drag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("znotes-drag-\(UUID().uuidString)"))
    var draggingSourceOperationMask: NSDragOperation = [.copy, .link, .generic]

    init(_ urls: [URL]) {
        super.init()
        draggingPasteboard.clearContents()
        draggingPasteboard.writeObjects(urls.map { $0 as NSURL })
    }

    deinit { draggingPasteboard.releaseGlobally() }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

/// Records what the terminal sends to its program.
private final class RecordingConsoleView: ZConsoleView {
    var sent: [UInt8] = []
    var activations = 0
    var text: String { String(decoding: sent, as: UTF8.self) }
    override func send(source: TerminalView, data: ArraySlice<UInt8>) { sent += data }
    override func activateApp() { activations += 1 }
}

/// Files and folders dragged onto the terminal: what is typed, what is refused, and how real shells read it.
final class ConsoleDropTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        folder = URL(fileURLWithPath: "/private/tmp/zn-drop-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func file(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data().write(to: url)
        return url
    }

    private func recordingView() -> RecordingConsoleView {
        RecordingConsoleView(frame: NSRect(x: 0, y: 0, width: 600, height: 200),
                             font: .monospacedSystemFont(ofSize: 13, weight: .regular), options: TerminalOptions())
    }

    func testDropTypesEscapedPathsOfFilesAndFoldersWithoutReturn() throws {
        let view = recordingView()
        XCTAssertTrue(view.registeredDraggedTypes.contains(.fileURL))
        let sub = folder.appendingPathComponent("my folder", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let drag = Drag([try file("a.txt"), sub])
        XCTAssertEqual(view.draggingEntered(drag), .copy)
        XCTAssertEqual(view.draggingUpdated(drag), .copy)
        XCTAssertEqual(view.sent, [], "nothing is typed before the drop")
        XCTAssertTrue(view.performDragOperation(drag))
        XCTAssertEqual(view.text, "\(folder.path)/a.txt \(folder.path)/my\\ folder")
    }

    func testDropMovesTheKeyboardFocusToTheTerminal() throws {
        let view = recordingView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let other = NSTextView(frame: NSRect(x: 0, y: 200, width: 600, height: 100))
        window.contentView?.addSubview(view)
        window.contentView?.addSubview(other)
        XCTAssertTrue(window.makeFirstResponder(other))
        XCTAssertTrue(view.performDragOperation(Drag([try file("a")])))
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertEqual(view.activations, 1, "also after a drag from another program")
    }

    /// Otherwise what somebody types on this computer during an end-to-end test gets into its terminal.
    func testDropInATestDoesNotActivateTheApp() throws {
        let view = recordingView()
        view.activatesAppOnDrop = false
        XCTAssertTrue(view.performDragOperation(Drag([try file("a")])))
        XCTAssertEqual(view.activations, 0)
        XCTAssertEqual(view.text, "\(folder.path)/a")

        for activates in [true, false] {
            let panel = ConsolePanelController(context: ConsoleContext(
                settings: TerminalSettings(), editorFontName: nil, editorFontSize: 13, restored: nil,
                defaultCwd: { "/" }, appVersion: "0", localeIdentifier: "en_US", activatesAppOnDrop: activates))
            defer { panel.terminateAll() }
            panel.startIfNeeded()
            let tab = try XCTUnwrap(panel.root.subviews.compactMap { $0 as? ZConsoleView }.first)
            XCTAssertEqual(tab.activatesAppOnDrop, activates, "every tab of the panel")
        }
    }

    func testDropIsABracketedPasteWhenTheProgramAskedForIt() throws {
        let view = recordingView()
        view.feed(text: "\u{1b}[?2004h")
        XCTAssertTrue(view.performDragOperation(Drag([try file("a b")])))
        XCTAssertEqual(view.text, "\u{1b}[200~\(folder.path)/a\\ b\u{1b}[201~")
    }

    func testFileReferenceURLIsTypedAsAPath() throws {
        let view = recordingView()
        let reference = try XCTUnwrap((try file("ref.txt") as NSURL).fileReferenceURL())
        XCTAssertTrue(view.performDragOperation(Drag([reference])))
        XCTAssertEqual(view.text, "\(folder.path)/ref.txt")
    }

    func testOneControlCharacterRefusesTheWholeDrop() throws {
        let view = recordingView()
        var refused = 0
        view.onFilesRejected = { refused += 1 }
        for bad in ["line\nbreak", "tab\there", "esc\u{1b}[201~", "c1\u{9b}x"] {
            XCTAssertFalse(view.performDragOperation(Drag([try file("good"), try file(bad)])), bad.debugDescription)
        }
        XCTAssertEqual(view.sent, [])
        XCTAssertEqual(refused, 4)
    }

    func testOtherDragsAreNotAccepted() throws {
        let view = recordingView()
        XCTAssertEqual(view.draggingEntered(Drag([URL(string: "https://example.com/")!])), [])
        let move = Drag([try file("a")])
        move.draggingSourceOperationMask = .move
        XCTAssertEqual(view.draggingEntered(move), [])
        XCTAssertFalse(view.performDragOperation(move))
        XCTAssertEqual(view.sent, [])
    }

    func testEndedTerminalDoesNotAcceptFiles() throws {
        var settings = TerminalSettings()
        settings.shell = "/no/such/shell" // the tab stays open and says why
        let session = ConsoleSession(cwd: "/", settings: settings, font: .monospacedSystemFont(ofSize: 13, weight: .regular))
        defer { ConsoleRegistry.shared.remove(session) }
        let drag = Drag([try file("a")])
        XCTAssertEqual(session.view.draggingEntered(drag), .copy, "control: a running tab accepts it")
        session.start(settings: settings, localeIdentifier: "en_US", appVersion: "0")
        XCTAssertEqual(session.view.draggingEntered(drag), [])
        XCTAssertFalse(session.view.performDragOperation(drag))
    }

    // MARK: Real shells

    /// AC-22: the command runs only after ↩ and gets exactly the two files. AC-23: the special names, one by one.
    private func checkShell(_ shell: String, _ args: [String]) throws {
        var settings = TerminalSettings()
        settings.shell = shell
        settings.shellArgs = args
        // No history or configuration of the person who runs the tests.
        settings.env = ["HISTFILE": "/dev/null", "XDG_CONFIG_HOME": folder.path, "XDG_DATA_HOME": folder.path,
                        "BASH_SILENCE_DEPRECATION_WARNING": "1"]
        let cwd = folder.path
        let panel = ConsolePanelController(context: ConsoleContext(
            settings: settings, editorFontName: nil, editorFontSize: 13, restored: nil,
            defaultCwd: { cwd }, appVersion: "0", localeIdentifier: "en_US", activatesAppOnDrop: false))
        var refused = 0
        panel.onFilesRejected = { refused += 1 }
        defer { panel.terminateAll() }
        panel.startIfNeeded()
        let tab = try XCTUnwrap(panel.root.subviews.compactMap { $0 as? ZConsoleView }.first)

        let ready = folder.appendingPathComponent("ready")
        panel.send(text: "echo > ready\r")
        try wait(for: ready)

        var step = 0
        /// Types `ls -d`, drops the files and returns what `ls` printed once ↩ was pressed.
        func ls(_ urls: [URL]) throws -> [String] {
            step += 1
            let out = folder.appendingPathComponent("out\(step)"), done = folder.appendingPathComponent("done\(step)")
            panel.send(text: "ls -d ")
            XCTAssertTrue(tab.performDragOperation(Drag(urls)))
            panel.send(text: " > out\(step); echo > done\(step)")
            pump(0.3)
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "nothing runs before ↩")
            panel.send(text: "\r")
            try wait(for: done)
            return try String(contentsOf: out, encoding: .utf8).split(separator: "\n").map(String.init)
        }

        let two = [try file("a.txt"), try file("мой файл.txt")]
        XCTAssertEqual(try ls(two).sorted(), two.map(\.path).sorted(), shell)
        for name in ["a'b.txt", "$(date).txt", "a;b.txt", "a,b.txt", "!x", "[a] {b} *~#^=%"] {
            let url = try file(name)
            XCTAssertEqual(try ls([url]), [url.path], "\(shell): \(name)")
        }

        // AC-24: nothing reaches the shell, which stays free for the next command.
        panel.send(text: "printf '[%s]' ")
        XCTAssertFalse(tab.performDragOperation(Drag([try file("line\nbreak")])))
        XCTAssertEqual(refused, 1)
        panel.send(text: " > empty; echo > last\r")
        try wait(for: folder.appendingPathComponent("last"))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("empty"), encoding: .utf8), "[]")
    }

    private func pump(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func wait(for url: URL) throws {
        let deadline = Date().addingTimeInterval(20)
        while !FileManager.default.fileExists(atPath: url.path), Date() < deadline { pump(0.02) }
        _ = try XCTUnwrap(FileManager.default.fileExists(atPath: url.path) ? true : nil, "no \(url.lastPathComponent)")
        pump(0.1) // the next prompt
    }

    func testDropIntoZsh() throws { try checkShell("/bin/zsh", ["-f", "-i"]) }
    func testDropIntoBash() throws { try checkShell("/bin/bash", ["--norc", "--noprofile", "-i"]) }

    func testDropIntoFish() throws {
        let folders = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        guard let fish = (folders + ["/opt/homebrew/bin", "/usr/local/bin"]).map({ $0 + "/fish" })
            .first(where: FileManager.default.isExecutableFile(atPath:)) else { throw XCTSkip("fish is not installed") }
        try checkShell(fish, ["--no-config", "-i"])
    }
}
