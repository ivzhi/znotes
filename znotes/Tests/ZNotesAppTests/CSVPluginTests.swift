import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The CSV plugin (plugins/csv/build.sh) in a real editor: its marks, and an app that is too old for it.
final class CSVPluginTests: DecorationTestCase {
    nonisolated(unsafe) private static var keepAlive: [Any] = []
    private let id = "dev.znotes.csv"
    private var support: URL!
    private var app: AppController!
    private let ui = PluginTestUI()
    private var runtime: PluginRuntime { app.plugins!.runtime }

    override func setUpWithError() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dist = package.appendingPathComponent("plugins/csv/dist")
        guard FileManager.default.fileExists(atPath: dist.appendingPathComponent("\(id)/plugin.json").path) else {
            if ProcessInfo.processInfo.environment["ZNOTES_RUST_REQUIRED"] == "1" { XCTFail("the CSV plugin is not built") }
            throw XCTSkip("the CSV plugin is not built (plugins/csv/build.sh)")
        }
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-csv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        setenv("ZNOTES_BUILTIN_PLUGINS_DIR", dist.path, 1)
        enablePluginTestCommands()
        setenv("ZNOTES_TEST_ALERT_ANSWER", "first", 1) // "the plugin was disabled" waits for nobody
        AppSettings().save()
        app = AppController()
        Self.keepAlive.append(app!)
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
    }

    override func tearDown() {
        for name in ["ZNOTES_SUPPORT_DIR", "ZNOTES_BUILTIN_PLUGINS_DIR", "ZNOTES_TEST_SCRIPT", "ZNOTES_TEST_ALERT_ANSWER"] { unsetenv(name) }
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

    // MARK: Marks

    /// An error is underlined on a background, a warning is only underlined, an empty line has a bar.
    func testMarks() throws {
        try open("a,b\n\"1\"x,2\n3\n\n4,5\n")
        try until(issues: 3)
        for (at, underlined) in [(0, false), (4, false), (7, true), (8, false), (11, true), (14, false)] {
            XCTAssertEqual(attribute(.underlineStyle, at: at, as: Int.self) != nil, underlined, "\(at)")
        }
        XCTAssertEqual(paragraph(at: 7)?.look?.backgrounds.map(\.color), [Decoration.Color.highlight.rawValue])
        XCTAssertEqual(paragraph(at: 11)?.look?.backgrounds.count, 0, "only underlined")
        XCTAssertEqual(paragraph(at: 13)?.look?.blocks.map(\.bar), [Decoration.Color.warning.rawValue])
        XCTAssertFalse(doc.isDirty)
    }

    func testMarksComeAndGo() throws {
        try open("a,b\n1,2\n")
        try until(issues: 0)
        select(7)
        type(",3")
        try until(issues: 1)
        XCTAssertNotNil(attribute(.underlineStyle, at: 8, as: Int.self))
        doc.undoManager.undo()
        try until(issues: 0)
        XCTAssertNil(attribute(.underlineStyle, at: 6, as: Int.self))
        type(",3")
        try until(issues: 1)
        runtime.disable(id)
        settle()
        XCTAssertNil(attribute(.underlineStyle, at: 8, as: Int.self), "the plugin is off")
        XCTAssertEqual(doc.text, "a,b\n1,2,3\n")
    }

    /// No marks for more than a thousand, all of them are counted.
    func testAThousandMarks() throws {
        try open("a,b\n1,2\n" + String(repeating: "\"x\"y,1\n", count: 1200))
        try until(issues: 1000)
        XCTAssertNotNil(attribute(.underlineStyle, at: 8 + 3, as: Int.self))
    }

    // MARK: Colors of the columns

    /// Neighbors differ, the fifth column is as the first; the marks of issues are over the colors.
    func testColumnsHaveColors() throws {
        try open("a,b,c,d,e\n\"x\ny\",\"2\"z,3,4,5\n")
        try until(issues: 1)
        let colors = [0, 2, 4, 6, 8].map { color(at: $0) }
        XCTAssertEqual(colors.dropFirst().prefix(3), [.linkColor, .secondaryLabelColor, .systemPurple])
        XCTAssertEqual(colors[0], colors[4])
        XCTAssertEqual(Set(colors).count, 4)
        XCTAssertEqual([13, 16, 21, 23, 25].map { color(at: $0) }, colors, "the record goes on in the next line")
        XCTAssertEqual(color(at: 1), colors[0], "a delimiter is as the text")
        XCTAssertNotNil(attribute(.underlineStyle, at: 19, as: Int.self))
        XCTAssertEqual(paragraph(at: 19)?.look?.backgrounds.map(\.color), [Decoration.Color.highlight.rawValue])
        XCTAssertEqual(color(at: 19), .linkColor)
    }

    /// With the same key, before the next check.
    func testColorsFollowTyping() throws {
        try open("a,b\n1,2\n")
        try until(issues: 0)
        select(4)
        type("0,")
        XCTAssertEqual(color(at: 6), .linkColor)
        XCTAssertEqual(color(at: 8), .secondaryLabelColor)
        doc.undoManager.undo()
        settle()
        XCTAssertEqual(color(at: 6), .linkColor)
        XCTAssertEqual(color(at: 4), color(at: 0))
    }

    func testColorsAreTurnedOnAndOff() throws {
        let text = "a,b\n1,2\n"
        try open(text)
        try until(issues: 0)
        let plain = color(at: 0)
        for want in [plain, .linkColor, plain] {
            XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: "colors", doc: doc), ZnStatus(ZN_OK))
            settle()
            XCTAssertEqual(color(at: 2), want)
        }
        XCTAssertEqual(doc.text, text)
        XCTAssertFalse(doc.isDirty)
    }

    /// The beginning of the record may be above the screen.
    func testAScrollKeepsTheColors() throws {
        let cell = "\"" + String(repeating: "one, two\n", count: 300) + "\""
        try open("a,b,c\n1,\(cell),3\n" + String(repeating: "4,5,6\n", count: 2000))
        try until(issues: 0)
        for line in [0, 150, 290, 303, 1500, 2300, 303, 20] {
            let start = editor.lineIndex.start(ofLine: line)
            tv.scrollRangeToVisible(NSRange(location: start, length: 0))
            settle()
            runtime.scrolled(doc)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05)) // SCROLL comes once per frame
            settle()
            switch line {
            case 0: XCTAssertEqual([0, 2, 4].map { color(at: $0) }, [color(at: 1), .linkColor, .secondaryLabelColor])
            case 1...300: XCTAssertEqual([0, 5].map { color(at: start + $0) }, [.linkColor, .linkColor], "\(line)")
            default: XCTAssertEqual([2, 4].map { color(at: start + $0) }, [.linkColor, .secondaryLabelColor], "\(line)")
            }
        }
    }

    // MARK: The delimiter

    /// The plugin is not told the line break of the tab. When that one has taken the place of line feeds, it says so.
    func testLineFeedsThatBecomeTheBreakOfTheTabAreTold() throws {
        let rows = 12_000
        try open(String(repeating: "a;b\n", count: rows))
        try until(issues: 0)
        doc.chooseLineEnding(.crlf)
        window.orderFront(nil)
        for command in ["convert", "test-done"] {
            XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: command, doc: doc), ZnStatus(ZN_OK))
            settle()
        }
        let want = "line breaks are now those of the tab", answer = support.appendingPathComponent("told.json")
        let deadline = Date().addingTimeInterval(8)
        var told = ""
        while !told.contains(want), !told.contains("переводы строк стали"), Date() < deadline {
            XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: "test-state:" + answer.path, doc: doc), ZnStatus(ZN_OK))
            settle()
            told = try String(contentsOf: answer, encoding: .utf8)
        }
        XCTAssertTrue(told.contains(want) || told.contains("переводы строк стали"), told)
        XCTAssertEqual(doc.text.utf16.count, rows * 5)
    }

    // MARK: An old znotes

    func testZnotesWithoutWhatThePluginNeeds() throws {
        let all = PluginRuntime.hostCapabilities
        defer { PluginRuntime.hostCapabilities = all }
        for name in ["panels.cover", "status", "commands.any_tab"] {
            PluginRuntime.hostCapabilities = all.subtracting([name])
            runtime.disable(id)
            let before = app.plugins!.notifications.count
            make("a,b\n1\n", ext: "csv")
            try? runtime.enable(id)
            settle()
            let told = app.plugins!.notifications.dropFirst(before)
            XCTAssertEqual(told.count, 1, "\(name): \(told)")
            let want = L("Плагину CSV нужна более новая версия znotes. Обновите znotes и включите плагин снова.",
                         "The CSV plugin needs a newer version of znotes. Update znotes and enable the plugin again.")
            XCTAssertTrue(told.first?.contains(want) == true, "\(told)")
            let record = try XCTUnwrap(runtime.store.records.first { $0.id == id })
            XCTAssertFalse(record.enabled)
            XCTAssertEqual(record.disabledReason(in: runtime.language), want)
            type("x")
            XCTAssertEqual(doc.text, "xa,b\n1\n")
        }
    }

    // MARK: Helpers

    private func color(at location: Int) -> NSColor? { attribute(.foregroundColor, at: location) }

    private func open(_ text: String) throws {
        if runtime.instances[id] == nil { try runtime.enable(id) }
        make(text, ext: "csv")
        ui.docs = [doc]
        runtime.ui = ui
        runtime.documentOpened(doc)
        runtime.activeDocumentChanged(doc)
    }

    /// The check of the last edit is over and has found so much.
    private func until(issues: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let answer = support.appendingPathComponent("state.json"), deadline = Date().addingTimeInterval(8)
        var last: [String: Any] = [:]
        while Date() < deadline {
            XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: "test-state:" + answer.path, doc: doc), ZnStatus(ZN_OK))
            settle()
            last = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: answer)) as? [String: Any])
            if last["busy"] as? Bool == false, last["issues"] as? Int == issues { return settle() }
        }
        XCTFail("\(last)", file: file, line: line)
    }
}
