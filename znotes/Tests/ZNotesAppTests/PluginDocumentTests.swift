import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The app as plugins see it, with these documents.
final class PluginTestUI: PluginHostUI {
    var docs: [Document] = []
    func pluginDocuments() -> [PluginDocument] { docs }
    func pluginActiveDocument() -> PluginDocument? { docs.first }
    func pluginUIChanged() {}
    func pluginPanelsChanged(_ doc: PluginDocument) {}
    func pluginMakePanelView(title: String) -> AnyObject { NSView() }
    func pluginRemovePanelSubviews(_ view: AnyObject) {}
    func pluginWasDisabled(id: String, name: String, reason: String) {}
    func pluginSettingValue(pluginID: String, key: String) -> JSONValue? { nil }
    /// Of the text of the first document, as in the app.
    func pluginEditorFontSize() -> Double { docs.first?.editor?.settings.fontSize ?? 13 }
    func pluginTextMargin() -> Double { 9 }
    func pluginWasDisabledAfterCrash(id: String, name: String, hostTwice: Bool) {}
}

/// Plugin edits in real tabs (Document + EditorController), including tabs that were never shown.
final class PluginDocumentTests: XCTestCase {
    private var root: URL!
    private var runtime: PluginRuntime!
    private var ui: PluginTestUI!
    private var plugin: UInt64 = 0
    private var changes: [(NSRange, String)] = []

    override func setUpWithError() throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-plugdoc-\(UUID().uuidString)")
        let src = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let pkg = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        cc.arguments = ["clang", "-dynamiclib", "-O1",
                        "-I", pkg.appendingPathComponent("Sources/ZNotesPluginABI/include").path,
                        pkg.appendingPathComponent("Tests/Fixtures/ZNTestPluginC/fixture.c").path,
                        "-o", src.appendingPathComponent("libfixture.dylib").path]
        try cc.run()
        cc.waitUntilExit()
        XCTAssertEqual(cc.terminationStatus, 0)
        try """
        {"id": "dev.znotes.docfixture", "name": {"ru": "Фикстура", "en": "Fixture"}, "version": "1.0.0", "api_version": 1,
         "library": "libfixture.dylib", "permissions": ["editor.read", "editor.write"], "activation": "global"}
        """.write(to: src.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        let store = PluginStore(root: root.appendingPathComponent("support/plugins"), builtinRoot: root.appendingPathComponent("builtin"))
        try store.install(try store.inspect(src), stripQuarantine: true)
        runtime = PluginRuntime(store: store)
        ui = PluginTestUI()
        runtime.ui = ui
        plugin = try runtime.enable("dev.znotes.docfixture").handle
        let rt = runtime!
        Document.onPluginTextChange = { [unowned self] doc, range, text in
            changes.append((range, text))
            rt.textChanged(doc, range: range, replacement: text)
        }
    }

    override func tearDownWithError() throws {
        for id in runtime.instances.keys { runtime.disable(id) }
        Document.onPluginTextChange = nil
        Document.diskLoader = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func apply(_ doc: Document, rev: UInt64, at: Int, length: Int = 0, _ text: String) -> ZnStatus {
        let host = PluginRuntime.hostTable.pointee
        let h = runtime.handle(for: doc)
        var utf8 = Array(text.utf8)
        return utf8.withUnsafeMutableBufferPointer { b in
            var e = ZnEdit(range: ZnRange(start: UInt32(at), len: UInt32(length)),
                           text: ZnStr(ptr: UnsafeRawPointer(b.baseAddress).map { $0.assumingMemoryBound(to: CChar.self) }, len: b.count))
            return withUnsafePointer(to: &e) { p in
                var name = Array("Test".utf8)
                return name.withUnsafeMutableBufferPointer { n in
                    host.apply_edits!(plugin, h, rev, ZnArray(ptr: UnsafeRawPointer(p), n: 1, elem_size: MemoryLayout<ZnEdit>.stride),
                                      ZnStr(ptr: UnsafeRawPointer(n.baseAddress).map { $0.assumingMemoryBound(to: CChar.self) }, len: n.count))
                }
            }
        }
    }

    /// Regression: the editor created for a background tab was not connected, so `rev` stopped growing.
    func testEditInBackgroundTabThenUserEditAdvancesRevision() throws {
        let doc = Document(text: "hello")
        ui.docs = [doc]
        XCTAssertNil(doc.editor, "never shown")
        let r0 = doc.pluginRevision
        XCTAssertEqual(apply(doc, rev: r0, at: 0, length: 1, "H"), ZnStatus(ZN_OK))
        XCTAssertEqual(doc.text, "Hello")
        let r1 = doc.pluginRevision
        XCTAssertGreaterThan(r1, r0)
        // The user now edits the tab (its editor was created by the plugin edit).
        let tv = try XCTUnwrap(doc.editor?.textView)
        tv.setSelectedRange(NSRange(location: 5, length: 0))
        tv.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(doc.text, "Hello!")
        XCTAssertGreaterThan(doc.pluginRevision, r1, "user edits after a plugin edit count")
        XCTAssertEqual(changes.last?.1, "!", "TEXT_CHANGED for the user edit")
        XCTAssertEqual(apply(doc, rev: r1, at: 0, "x"), ZnStatus(ZN_ERR_STALE_REV))
        XCTAssertEqual(apply(doc, rev: doc.pluginRevision, at: 0, "x"), ZnStatus(ZN_OK))
        XCTAssertEqual(doc.text, "xHello!")
    }

    /// Indent editing (auto-indent on Enter, Backspace by level, converting indentation) in an open tab counts as
    /// a change for plugins like any other edit.
    func testIndentEditsInOpenTabAdvanceRevisionAndReportChanges() throws {
        // .js: block rules apply (plain text knows no blocks).
        let doc = Document(text: "if (x) {", fileURL: URL(fileURLWithPath: "/tmp/znotes-plugdoc-indent.js"))
        doc.undoManager.groupsByEvent = false
        ui.docs = [doc]
        let editor = doc.makeEditorIfNeeded(settings: AppSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = editor.scrollView
        doc.wasShown = true
        let tv = editor.textView
        var rev = doc.pluginRevision
        func expectChange(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertGreaterThan(doc.pluginRevision, rev, what, file: file, line: line)
            XCTAssertFalse(changes.isEmpty, "TEXT_CHANGED for \(what)", file: file, line: line)
            rev = doc.pluginRevision
            changes = []
        }
        func grouped(_ body: () -> Void) { doc.undoManager.beginUndoGrouping(); body(); doc.undoManager.endUndoGrouping() }
        tv.setSelectedRange(NSRange(location: 8, length: 0))
        grouped { tv.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
        XCTAssertEqual(doc.text, "if (x) {\n    ", "Enter after { adds a level")
        expectChange("auto-indent")
        grouped { tv.doCommand(by: #selector(NSResponder.deleteBackward(_:))) }
        XCTAssertEqual(doc.text, "if (x) {\n", "Backspace takes one level off")
        expectChange("backspace by level")
        grouped { tv.insertText("    y", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        expectChange("typing")
        grouped { XCTAssertTrue(tv.convertIndentation(to: .tabs)) }
        XCTAssertEqual(doc.text, "if (x) {\n\ty")
        expectChange("convert indentation")
        XCTAssertEqual(apply(doc, rev: rev - 1, at: 0, "x"), ZnStatus(ZN_ERR_STALE_REV))
    }

    /// Text set while a tab has no editor (e.g. a reload) is a change too.
    func testTextChangeWithoutEditorAdvancesRevision() {
        let doc = Document(text: "a")
        let r0 = doc.revision
        doc.text = "bb"
        XCTAssertEqual(doc.revision, r0 + 1)
        XCTAssertEqual(changes.last.map { [$0.0.location, $0.0.length] }, [0, 1])
    }

    /// Regression: a restored tab whose file is not read yet lost the plugin's edit when it was loaded on show.
    func testEditInTabNotLoadedFromDiskKeepsTheEdit() throws {
        let url = root.appendingPathComponent("note.txt")
        try "disk text".write(to: url, atomically: true, encoding: .utf8)
        let doc = Document(fileURL: url)
        doc.needsLoadFromDisk = true
        var loads = 0
        Document.diskLoader = { d in
            loads += 1
            d.needsLoadFromDisk = false
            if let data = try? Data(contentsOf: url), let decoded = try? TextCodec.decode(data) { d.apply(decoded, initialLoad: true) }
        }
        ui.docs = [doc]
        _ = (doc.pluginText, doc.pluginRevision)
        XCTAssertEqual(loads, 0, "the getters do not touch the disk")
        var info = ZnDocInfo()
        info.struct_size = UInt32(MemoryLayout<ZnDocInfo>.size)
        XCTAssertEqual(PluginRuntime.hostTable.pointee.doc_info!(plugin, runtime.handle(for: doc), &info), ZnStatus(ZN_OK))
        free(info.path.ptr)
        XCTAssertEqual(loads, 1, "the plugin's first call reads the file")
        XCTAssertEqual(info.length, 9)
        let rev = doc.pluginRevision
        XCTAssertEqual(doc.pluginText as String, "disk text")
        XCTAssertTrue(changes.isEmpty, "reading the file is not a change")
        XCTAssertEqual(apply(doc, rev: rev, at: 0, ">"), ZnStatus(ZN_OK))
        XCTAssertFalse(doc.needsLoadFromDisk, "showing the tab later does not read the file over the edit")
        XCTAssertEqual(doc.text, ">disk text")
        XCTAssertEqual(loads, 1)
    }
}
