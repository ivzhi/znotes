import Darwin
import Foundation
import XCTest
import ZNotesCore
import ZNotesPluginABI
@testable import ZNotesPlugins

/// Package root, from this file's path (Tests/ZNotesPluginsTests/Support.swift).
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// Compiles the C fixture into a plugin folder (plugin.json + dylib). Variants are -D flags of fixture.c.
enum Fixture {
    nonisolated(unsafe) static var cache: [String: URL] = [:]
    /// The built libraries, removed when the test process ends.
    static let cacheDirectory: URL = {
        atexit { try? FileManager.default.removeItem(at: Fixture.cacheDirectory) }
        return FileManager.default.temporaryDirectory.appendingPathComponent("znotes-fixture-cache-\(UUID().uuidString)")
    }()

    static func build(id: String = "dev.znotes.fixture", version: String = "1.0.0", apiVersion: Int = 1,
                      defines: [String] = [], activation: String = "\"global\"", settings: String = "[]",
                      name: String = #"{"ru": "Фикстура", "en": "Fixture"}"#, source: URL? = nil, include: URL? = nil,
                      in root: URL) throws -> URL {
        let folder = root.appendingPathComponent("src-\(id)-\(version)-\(defines.joined().hashValue)-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lib = folder.appendingPathComponent("libfixture.dylib")
        let include = include ?? packageRoot.appendingPathComponent("Sources/ZNotesPluginABI/include")
        let source = source ?? packageRoot.appendingPathComponent("Tests/Fixtures/ZNTestPluginC/fixture.c")
        let key = ([source.path, include.path] + defines).joined(separator: " ")
        if let cached = cache[key] {
            try FileManager.default.copyItem(at: cached, to: lib)
        } else {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            p.arguments = ["clang", "-dynamiclib", "-O1", "-Wall",
                           "-I", include.path,
                           source.path,
                           "-o", lib.path] + defines.map { "-D" + $0 }
            let err = Pipe()
            p.standardError = err
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)])
            }
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let keep = cacheDirectory.appendingPathComponent("\(UUID().uuidString).dylib")
            try FileManager.default.copyItem(at: lib, to: keep)
            cache[key] = keep
        }
        let manifest = """
        {"id": "\(id)", "name": \(name), "version": "\(version)", "api_version": \(apiVersion),
         "library": "libfixture.dylib", "permissions": ["editor.read", "editor.write", "ui"], "activation": \(activation),
         "settings": \(settings)}
        """
        try manifest.write(to: folder.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        return folder
    }

    /// A function exported by a loaded fixture image.
    static func symbol<T>(_ name: String, in folder: URL, as: T.Type) -> T? {
        guard let h = dlopen(folder.appendingPathComponent("libfixture.dylib").path, RTLD_NOW | RTLD_NOLOAD),
              let s = dlsym(h, name) else { return nil }
        return unsafeBitCast(s, to: T.self)
    }
}

/// In-memory document.
final class FakeDoc: PluginDocument {
    let pluginDocumentID = UUID()
    let storage: NSMutableString
    var pluginRevision: UInt64 = 1
    var pluginFilePath: String?
    var pluginIsDirty = false
    var selection = PluginSelection(kind: .linear, ranges: [NSRange(location: 0, length: 0)])
    var applyCount = 0
    var undoNames: [String] = []
    weak var runtime: PluginRuntime?

    init(_ text: String, path: String? = nil) {
        storage = NSMutableString(string: text)
        pluginFilePath = path
    }

    var text: String { storage as String }
    var loads = 0
    func pluginLoadIfNeeded() { loads += 1 }
    var pluginText: NSString { storage }

    func pluginApply(_ edits: [(range: NSRange, text: String)], undoName: String) {
        applyCount += 1
        undoNames.append(undoName)
        for e in edits.reversed() {
            storage.replaceCharacters(in: e.range, with: e.text)
            pluginRevision += 1
            runtime?.textChanged(self, range: e.range, replacement: e.text)
        }
    }

    func pluginSelection() -> PluginSelection { selection }
    func pluginSetSelection(_ ranges: [NSRange]) { selection = PluginSelection(kind: ranges.count > 1 ? .multi : .linear, ranges: ranges) }
    var tableCursor: PluginTableCursor?
    var tableCursorsSet: [[Int]] = []
    func pluginTableCursor() -> PluginTableCursor? { tableCursor }
    func pluginSetTableCursor(row: Int, column: Int, plugin: String) -> Bool {
        if let tableCursor, tableCursor.table.layer.plugin != plugin { return false }
        tableCursorsSet.append([row, column])
        return true
    }
    func pluginVisibleRange() -> NSRange? { NSRange(location: 0, length: storage.length) }
    var scrolls: [(offset: Int, center: Bool)] = []
    func pluginScroll(to offset: Int, center: Bool) { scrolls.append((offset, center)) }

    var layers: [DecorationStore.LayerID: [Decoration]] = [:]
    func pluginSetDecorations(_ decorations: [Decoration], layer: DecorationStore.LayerID, revision: UInt64) throws { layers[layer] = decorations }
    func pluginClearDecorations(_ layer: DecorationStore.LayerID) { layers[layer] = nil }
    /// Runs before the layers of a plugin go.
    var onRemoveDecorations: (String) -> Void = { _ in }
    var columnPlugins: Set<String> = []
    func pluginSetTextColumn(_ on: Bool, plugin: String) {
        if on { columnPlugins.insert(plugin) } else { columnPlugins.remove(plugin) }
    }
    func pluginRemoveDecorations(of plugin: String) {
        columnPlugins.remove(plugin)
        onRemoveDecorations(plugin)
        layers = layers.filter { $0.key.plugin != plugin }
    }
    var listCommands: [(command: ListCommand, target: NSRange?)] = []
    func pluginRunListCommand(_ command: ListCommand, target: NSRange?) { listCommands.append((command, target)) }
    /// Answers of the saves that wait; nil: the tab cannot be saved.
    var saves: [(Bool) -> Void]? = []
    func pluginSave(done: @escaping (Bool) -> Void) -> Bool {
        saves?.append(done)
        return saves != nil
    }
}

final class FakeUI: PluginHostUI {
    var docs: [FakeDoc] = []
    var uiChanges = 0
    var disabled: [(id: String, reason: String)] = []
    var settings: [String: [String: JSONValue]] = [:]

    func pluginDocuments() -> [PluginDocument] { docs }
    func pluginActiveDocument() -> PluginDocument? { docs.first }
    var panelChanges = 0
    /// Panel containers, and those whose subviews were removed.
    final class Container { let title: String; var cleared = false; init(_ t: String) { title = t } }
    func pluginPanelsChanged(_ doc: PluginDocument) { panelChanges += 1 }
    var statusChanges = 0
    func pluginStatusChanged(_ doc: PluginDocument) { statusChanges += 1 }
    var makePanelView: (String) -> AnyObject = { Container($0) }
    func pluginMakePanelView(title: String) -> AnyObject { makePanelView(title) }
    func pluginRemovePanelSubviews(_ view: AnyObject) { (view as? Container)?.cleared = true }
    func pluginUIChanged() { uiChanges += 1 }
    func pluginWasDisabled(id: String, name: String, reason: String) { disabled.append((id, reason)) }
    func pluginSettingValue(pluginID: String, key: String) -> JSONValue? { settings[pluginID]?[key] }
    var fontSize = 13.0
    func pluginEditorFontSize() -> Double { fontSize }
    var textMargin = 9.0
    func pluginTextMargin() -> Double { textMargin }
    var textColumn: (unit: String, value: Double)?
    func pluginTextColumn() -> (unit: String, value: Double)? { textColumn }
    var crashDisabled: [String] = []
    func pluginWasDisabledAfterCrash(id: String, name: String, hostTwice: Bool) { crashDisabled.append(id) }
}

/// A temporary support directory with a store, a runtime and a fake UI.
class PluginTestCase: XCTestCase {
    var root: URL!
    var store: PluginStore!
    var runtime: PluginRuntime!
    var ui: FakeUI!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-plugins-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        makeRuntime()
    }

    func makeRuntime() {
        store = PluginStore(root: root.appendingPathComponent("support/plugins"), builtinRoot: root.appendingPathComponent("builtin"))
        runtime = PluginRuntime(store: store)
        ui = FakeUI()
        runtime.ui = ui
    }

    override func tearDownWithError() throws {
        for id in runtime.instances.keys { runtime.disable(id) }
        try? FileManager.default.removeItem(at: root)
    }

    var host: ZnHostApiV1 { PluginRuntime.hostTable.pointee }

    func doc(_ text: String, path: String? = nil) -> FakeDoc {
        let d = FakeDoc(text, path: path)
        d.runtime = runtime
        ui.docs.append(d)
        runtime.documentOpened(d)
        return d
    }

    @discardableResult
    func install(_ folder: URL) throws -> PluginRecord {
        try store.install(try store.inspect(folder), stripQuarantine: true)
    }

    /// Builds, installs and enables a fixture.
    @discardableResult
    func enableFixture(id: String = "dev.znotes.fixture", version: String = "1.0.0", defines: [String] = [],
                       activation: String = "\"global\"", settings: String = "[]") throws -> (PluginInstance, URL) {
        let folder = try Fixture.build(id: id, version: version, defines: defines, activation: activation, settings: settings, in: root)
        let r = try install(folder)
        let inst = try runtime.enable(id)
        return (inst, store.directory(of: r))
    }
}

func znstr<R>(_ s: String, _ body: (ZnStr) -> R) -> R {
    var s = s
    return s.withUTF8 { b in body(ZnStr(ptr: UnsafeRawPointer(b.baseAddress)?.assumingMemoryBound(to: CChar.self), len: b.count)) }
}

/// Calls apply_edits with edits laid out `stride` bytes apart (to test elem_size handling).
func applyEdits(_ host: ZnHostApiV1, _ plugin: UInt64, _ doc: UInt64, rev: UInt64,
                _ edits: [(Int, Int, String)], stride: Int = MemoryLayout<ZnEdit>.stride) -> ZnStatus {
    let texts = edits.map { Array($0.2.utf8) }
    // Room for a full ZnEdit after the last element even when `stride` is smaller than one.
    let bytes = stride * edits.count + MemoryLayout<ZnEdit>.size
    let buf = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
    defer { buf.deallocate() }
    memset(buf, 0xAB, bytes)
    return withExtendedLifetime(texts) {
        var ptrs: [UnsafeMutablePointer<UInt8>] = []
        defer { ptrs.forEach { $0.deallocate() } }
        for (i, e) in edits.enumerated() {
            let t = texts[i]
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, t.count))
            p.initialize(from: t, count: t.count)
            ptrs.append(p)
            var edit = ZnEdit(range: ZnRange(start: UInt32(e.0), len: UInt32(e.1)),
                              text: ZnStr(ptr: UnsafeRawPointer(p).assumingMemoryBound(to: CChar.self), len: t.count))
            (buf + i * stride).copyMemory(from: &edit, byteCount: MemoryLayout<ZnEdit>.size)
        }
        return znstr("Test") { name in
            host.apply_edits!(plugin, doc, rev, ZnArray(ptr: buf, n: edits.count, elem_size: stride), name)
        }
    }
}
