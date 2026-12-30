import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The built-in Markdown plugin (plugins/markdown/build.sh) in a real editor, in the WYSIWYG mode.
class MarkdownEditorTestCase: DecorationTestCase {
    nonisolated(unsafe) private static var keepAlive: [Any] = []
    let id = "dev.znotes.markdown"
    private(set) var support: URL!
    private(set) var app: AppController!
    private let ui = PluginTestUI()
    /// How many seconds `until` waits. Every test starts with this value: more only where a test needs it, so that a hang is found soon.
    var limit: TimeInterval = 8
    var runtime: PluginRuntime { app.plugins!.runtime }

    override func setUpWithError() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dist = package.appendingPathComponent("plugins/markdown/dist")
        guard FileManager.default.fileExists(atPath: dist.appendingPathComponent("\(id)/plugin.json").path) else {
            if ProcessInfo.processInfo.environment["ZNOTES_RUST_REQUIRED"] == "1" { XCTFail("the Markdown plugin is not built") }
            throw XCTSkip("the Markdown plugin is not built (plugins/markdown/build.sh)")
        }
        _ = NSApplication.shared
        MainActor.assumeIsolated { releaseClosedWindows }
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-wysiwyg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        setenv("ZNOTES_BUILTIN_PLUGINS_DIR", dist.path, 1)
        enablePluginTestCommands()
        AppSettings().save()
        app = AppController()
        Self.keepAlive.append(app!)
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        if runtime.instances[id] == nil { try runtime.enable(id) }
    }

    override func tearDown() {
        for name in ["ZNOTES_SUPPORT_DIR", "ZNOTES_BUILTIN_PLUGINS_DIR", "ZNOTES_TEST_SCRIPT"] { unsetenv(name) }
        if let app {
            for i in runtime.instances.keys { runtime.disable(i) }
            for w in app.windowControllers { w.window?.close() }
        }
        super.tearDown()
        Document.onPluginTextChange = nil
        Document.widgetHost = nil
        Document.saver = nil
        if let support { try? FileManager.default.removeItem(at: support) }
    }

    /// Opens the text in the WYSIWYG mode.
    func open(_ text: String, caret: Int = 0, size: NSSize = NSSize(width: 600, height: 400)) throws {
        make(text, caret: caret, size: size)
        doc.fileURL = support.appendingPathComponent("a.md")
        ui.docs = [doc]
        runtime.ui = ui
        runtime.documentOpened(doc)
        runtime.activeDocumentChanged(doc)
        run("mode-wysiwyg")
        try until { $0["formatted"] as? Bool == true }
    }

    func run(_ command: String) {
        XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: command, doc: doc), ZnStatus(ZN_OK), command)
        settle()
    }

    func state() throws -> [String: Any] {
        let file = support.appendingPathComponent("state.json")
        run("test-state:" + file.path)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    func until(file: StaticString = #filePath, line: UInt = #line, _ isReady: ([String: Any]) -> Bool) throws {
        let deadline = Date().addingTimeInterval(limit)
        var last = try state()
        while !isReady(last), Date() < deadline { last = try state() }
        XCTAssertTrue(isReady(last), "\(last)", file: file, line: line)
    }
}
