import AppKit
import XCTest
import ZNotesCore
import ZNotesPluginABI
@testable import ZNotesPlugins

/// Plugins in any language: AC-15 and AC-16 for plugins in C, Swift and Rust, the order of the sources of a text, and
/// plugins built before `translate` was added.
final class LanguageTests: PluginTestCase {
    private let three = #"{"ru": "Имя", "en": "Name", "es": "Nombre"}"#

    private func setLanguage(_ code: String) { runtime.language = LanguageTag(code)! }

    private func copy(_ file: URL, id: String, name: String) throws -> URL {
        let folder = root.appendingPathComponent("src-\(id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(file.lastPathComponent))
        try """
        {"id": "\(id)", "name": \(name), "version": "1.0.0", "api_version": 1, "library": "\(file.lastPathComponent)",
         "activation": "global"}
        """.write(to: folder.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        return folder
    }

    private func rustExample() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        let dist = env["ZNOTES_RUST_EXAMPLE"].map { URL(fileURLWithPath: $0) }
            ?? packageRoot.appendingPathComponent("sdk/rust/examples/uppercase/dist/uppercase")
        guard FileManager.default.fileExists(atPath: dist.appendingPathComponent("plugin.json").path) else {
            if env["ZNOTES_RUST_REQUIRED"] == "1" { XCTFail("Rust example not built at \(dist.path)") }
            throw XCTSkip("Rust example not built (sdk/rust/examples/uppercase/build.sh)")
        }
        return dist
    }

    /// The plugin is started anew, as after a restart of znotes in this language.
    private func start(_ id: String, _ language: String) throws -> PluginInstance {
        runtime.disable(id)
        setLanguage(language)
        return try runtime.enable(id)
    }

    private func title(_ inst: PluginInstance, _ command: String) throws -> String {
        runtime.text(try XCTUnwrap(runtime.commands.commands(of: inst.id).first { $0.id == command }).title, of: inst)
    }

    // MARK: AC-15, AC-16

    func testPluginInC() throws {
        let id = "dev.znotes.c"
        let settings = #"[{"key": "k", "type": "bool", "title": {"ru": "Да", "en": "Yes", "es": "Sí"}}]"#
        try install(try Fixture.build(id: id, defines: ["FIX_TEXTS"], settings: settings, name: three, in: root))
        let d = doc("x")
        for (language, name, text, setting) in [("ru", "Имя", "Три", "Да"), ("en", "Name", "Three", "Yes"), ("es", "Nombre", "Tres", "Sí"),
                                                ("es-MX", "Nombre", "Tres", "Sí"), ("pt-BR", "Name", "Three", "Yes")] {
            let inst = try start(id, language)
            XCTAssertEqual(runtime.text(inst.manifest.name, of: inst), name, language)
            XCTAssertEqual(runtime.text(try XCTUnwrap(inst.manifest.settings.first?.title), of: inst), setting, language)
            XCTAssertEqual(try title(inst, "three"), text, language)
            XCTAssertEqual(runtime.toolbarItems(for: d).filter { $0.kind != .separator }.map(\.title), [text], language)
            XCTAssertEqual(try title(inst, "one"), "Одна", "a single string is the same in \(language)")
        }
    }

    /// A Russian and English pair in the manifest and in a command.
    func testPairInC() throws {
        try install(try Fixture.build(in: root))
        for (language, name, text) in [("ru", "Фикстура", "В верхний регистр"), ("en", "Fixture", "Uppercase"), ("es", "Fixture", "Uppercase")] {
            let inst = try start("dev.znotes.fixture", language)
            XCTAssertEqual(runtime.text(inst.manifest.name, of: inst), name)
            XCTAssertEqual(try title(inst, "upper"), text)
        }
    }

    func testPluginInSwift() throws {
        let lib = try SwiftKitTests().swiftFixtureLibrary(), id = "dev.znotes.swift-texts"
        try install(try copy(lib, id: id, name: three))
        let d = doc("x")
        for (language, name, panel, button, pair) in [
            ("ru", "Имя", "Панель", "АА", "В верхний регистр (Swift)"), ("en", "Name", "Panel", "AA", "Uppercase (Swift)"),
            ("es", "Nombre", "Panel lateral", "AA (es)", "Uppercase (Swift)"), ("pt-BR", "Name", "Panel", "AA", "Uppercase (Swift)"),
        ] {
            let inst = try start(id, language)
            XCTAssertEqual(runtime.text(inst.manifest.name, of: inst), name, language)
            XCTAssertEqual(try title(inst, "panel"), panel, language)
            XCTAssertEqual(runtime.toolbarItems(for: d).filter { $0.kind != .separator }.map(\.title), [button], language)
            XCTAssertEqual(try title(inst, "upper"), pair, language)
            XCTAssertEqual(try title(inst, "nothing"), "Ничего", language)
        }
    }

    func testPluginInRust() throws {
        let id = "dev.znotes.uppercase"
        try install(try rustExample())
        let d = doc("x")
        for (language, about, upper, pair) in [
            ("ru", "Пример", "В верхний регистр", "Сплит справа"), ("en", "Example", "Uppercase", "Split on the Right"),
            ("es", "Complemento", "Mayúsculas", "Split on the Right"), ("pt-BR", "Example", "Uppercase", "Split on the Right"),
        ] {
            let inst = try start(id, language)
            XCTAssertEqual(runtime.text(inst.manifest.name, of: inst), "Uppercase", "a single string")
            XCTAssertTrue(runtime.text(try XCTUnwrap(inst.manifest.description), of: inst).hasPrefix(about), language)
            XCTAssertEqual(try title(inst, "upper"), upper, language)
            XCTAssertEqual(runtime.toolbarItems(for: d).filter { $0.kind != .separator }.map(\.title), [upper], language)
            XCTAssertEqual(try title(inst, "split-right"), pair, language)
        }
    }

    // MARK: Language plugin → own translation → English

    private func translate(_ inst: PluginInstance, _ en: String) -> (status: ZnStatus, text: String?) {
        var b = ZnBuf()
        let rc = znstr(en) { host.translate!(inst.handle, $0, &b) }
        guard rc == ZnStatus(ZN_OK) else { return (rc, nil) }
        defer { host.buf_free!(b.ptr) }
        return (rc, String(decoding: UnsafeBufferPointer(start: b.ptr, count: b.len), as: UTF8.self))
    }

    /// Two equal plugins, one shipped with znotes and one installed.
    private func builtinAndInstalled(_ build: (String) throws -> URL) throws -> (builtin: String, installed: String) {
        let builtin = "dev.znotes.a-builtin", installed = "dev.znotes.b-installed"
        let dir = root.appendingPathComponent("builtin")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try build(builtin), to: dir.appendingPathComponent(builtin))
        makeRuntime()
        try install(try build(installed))
        return (builtin, installed)
    }

    private func checkOrder(command: String, own: String, en: String, _ build: (String) throws -> URL) throws {
        let ids = try builtinAndInstalled(build)
        // The catalog has texts for both plugins; the installed one must not get its texts.
        var catalog = [en: "\(en) (catalog)", "Name": "Name (catalog)"]
        runtime.pluginTranslations = { _, en in catalog[en] }
        var builtin = try start(ids.builtin, "es")
        let installed = try start(ids.installed, "es")
        XCTAssertEqual(try title(builtin, command), "\(en) (catalog)")
        XCTAssertEqual(runtime.text(builtin.manifest.name, of: builtin), "Name (catalog)")
        XCTAssertEqual(try title(installed, command), own)
        XCTAssertEqual(runtime.text(installed.manifest.name, of: installed), "Nombre")
        let records = try [ids.builtin, ids.installed].map { try XCTUnwrap(store.record($0)) }
        XCTAssertEqual(records.map { runtime.text(builtin.manifest.name, of: $0) }, ["Name (catalog)", "Nombre"], "not loaded")
        // No translation, or an empty one: the plugin's own, and without that English.
        catalog = [en: ""]
        builtin = try start(ids.builtin, "es")
        XCTAssertEqual(try title(builtin, command), own)
        XCTAssertEqual(runtime.text(builtin.manifest.name, of: builtin), "Nombre")
        builtin = try start(ids.builtin, "de")
        XCTAssertEqual(try title(builtin, command), en)
        XCTAssertEqual(runtime.text(builtin.manifest.name, of: builtin), "Name")
    }

    func testOrderInC() throws {
        try checkOrder(command: "three", own: "Tres", en: "Three") { try Fixture.build(id: $0, defines: ["FIX_TEXTS"], name: three, in: root) }
    }

    func testOrderInSwift() throws {
        let lib = try SwiftKitTests().swiftFixtureLibrary()
        try checkOrder(command: "panel", own: "Panel lateral", en: "Panel") { try copy(lib, id: $0, name: three) }
    }

    func testOrderInRust() throws {
        let lib = try rustExample().appendingPathComponent("libuppercase.dylib")
        try checkOrder(command: "upper", own: "Mayúsculas", en: "Uppercase") { try copy(lib, id: $0, name: three) }
    }

    /// The built-in Markdown plugin: everything it shows goes through the language plugin.
    func testMarkdownPluginTakesTheCatalog() throws {
        let dist = packageRoot.appendingPathComponent("plugins/markdown/dist/dev.znotes.markdown")
        guard FileManager.default.fileExists(atPath: dist.path) else {
            if ProcessInfo.processInfo.environment["ZNOTES_RUST_REQUIRED"] == "1" { XCTFail("the Markdown plugin is not built") }
            throw XCTSkip("the Markdown plugin is not built (plugins/markdown/build.sh)")
        }
        let dir = root.appendingPathComponent("builtin")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: dist, to: dir.appendingPathComponent("dev.znotes.markdown"))
        makeRuntime()
        ui.makePanelView = { _ in NSView() }
        let d = doc("# x", path: "/tmp/a.md")
        for (language, catalog, mark) in [("ru", false, ""), ("es", false, ""), ("es", true, "¡")] {
            runtime.pluginTranslations = catalog ? { "¡\($1) \($0)" } : nil
            let inst = try start("dev.znotes.markdown", language)
            let shown = runtime.commands.commands(of: inst.id).map { runtime.text($0.title, of: inst) }
                + runtime.toolbarItems(for: d).filter { $0.kind != .separator }.map(\.title) + [inst.manifest.description, inst.manifest.settings[0].title].map { runtime.text($0!, of: inst) }
            XCTAssertEqual(shown.count, 71)
            for text in shown {
                XCTAssertTrue(text.hasPrefix(mark), text)
                if text == "WYSIWYG" { continue } // in every language
                XCTAssertEqual(text.contains { ("а"..."я").contains($0) }, language == "ru", text)
            }
            let panel = try XCTUnwrap(runtime.panels.values.first { $0.pluginID == inst.id })
            XCTAssertEqual(panel.title, language == "ru" ? "Рендер Markdown" : catalog ? "¡Markdown Preview dev.znotes.markdown" : "Markdown Preview")
        }
    }

    /// A pair given to `register_command` by a built-in plugin is translated by znotes.
    func testPairOfABuiltinPlugin() throws {
        let ids = try builtinAndInstalled { try Fixture.build(id: $0, in: root) }
        runtime.pluginTranslations = { id, en in en == "Uppercase" ? "Mayúsculas de \(id)" : nil }
        XCTAssertEqual(try title(try start(ids.builtin, "es"), "upper"), "Mayúsculas de \(ids.builtin)")
        XCTAssertEqual(try title(try start(ids.installed, "es"), "upper"), "Uppercase")
    }

    func testTranslateStatusCodes() throws {
        let ids = try builtinAndInstalled { try Fixture.build(id: $0, in: root) }
        let builtin = try start(ids.builtin, "es"), installed = try start(ids.installed, "es")
        XCTAssertEqual(translate(builtin, "Split").status, ZnStatus(ZN_ERR_NOT_FOUND), "no language plugin")
        var asked: [String] = []
        runtime.pluginTranslations = { id, en in asked.append(id); return en == "Split" ? "Dividir" : nil }
        XCTAssertEqual(translate(builtin, "Split").text, "Dividir")
        XCTAssertEqual(translate(builtin, "Nope").status, ZnStatus(ZN_ERR_NOT_FOUND))
        XCTAssertEqual(translate(builtin, "").status, ZnStatus(ZN_ERR_NOT_FOUND))
        XCTAssertEqual(translate(installed, "Split").status, ZnStatus(ZN_ERR_NOT_FOUND))
        XCTAssertEqual(Set(asked), [ids.builtin])
        XCTAssertEqual(znstr("Split") { host.translate!(builtin.handle, $0, nil) }, ZnStatus(ZN_ERR_INVALID_ARG))
        var b = ZnBuf()
        let bad: [CChar] = [-1, -2]
        XCTAssertEqual(bad.withUnsafeBufferPointer { host.translate!(builtin.handle, ZnStr(ptr: $0.baseAddress, len: 2), &b) },
                       ZnStatus(ZN_ERR_INVALID_UTF8))
        nonisolated(unsafe) var offMain = ZnStatus(ZN_OK)
        let table = host, handle = builtin.handle, done = expectation(description: "thread")
        Thread.detachNewThread {
            var b = ZnBuf()
            offMain = znstr("Split") { table.translate!(handle, $0, &b) }
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(offMain, ZnStatus(ZN_ERR_WRONG_THREAD))
        runtime.disable(ids.builtin)
        XCTAssertEqual(translate(builtin, "Split").status, ZnStatus(ZN_ERR_STALE))
    }

    func testHostLanguageIsTheInterfaceLanguage() throws {
        let (inst, _) = try enableFixture()
        for code in ["ru", "en", "es", "pt-BR"] {
            setLanguage(code)
            var b = ZnBuf()
            XCTAssertEqual(znstr("host.language") { host.setting_string!(inst.handle, $0, &b) }, ZnStatus(ZN_OK))
            XCTAssertEqual(String(decoding: UnsafeBufferPointer(start: b.ptr, count: b.len), as: UTF8.self), code)
            host.buf_free!(b.ptr)
        }
    }

    // MARK: Plugins built before the change

    func testPluginBuiltWithTheOldHeader() throws {
        XCTAssertEqual(ZN_ABI_DRAFT_REVISION, 4)
        XCTAssertEqual(MemoryLayout<ZnHostApiV1>.offset(of: \.translate), 248, "the size of the table before the change")
        // The header without `translate` and what was added after it.
        let include = root.appendingPathComponent("old-include")
        try FileManager.default.createDirectory(at: include, withIntermediateDirectories: true)
        let header = try String(contentsOf: packageRoot.appendingPathComponent("Sources/ZNotesPluginABI/include/znotes_plugin.h"), encoding: .utf8)
        let field = "    ZnStatus (*translate)(ZnPlugin self, ZnStr en, ZnBuf *out);\n"
        let later = "    ZnStatus (*run_host_command)(ZnPlugin self, ZnDoc doc, uint64_t base_rev, ZnStr id, const ZnRange *target);\n"
        XCTAssertTrue(header.contains(field))
        let last = """
            ZnStatus (*table_cursor_get)(ZnPlugin self, ZnDoc doc, ZnTableCursor *out);
            ZnStatus (*table_cursor_set)(ZnPlugin self, ZnDoc doc, uint32_t row, uint32_t column);

        """
        XCTAssertTrue(header.contains(later))
        let column = "    ZnStatus (*set_text_column)(ZnPlugin self, ZnDoc doc, bool on);\n"
        let status = "    ZnStatus (*set_status)(ZnPlugin self, ZnDoc doc, ZnStr text);\n"
        XCTAssertTrue(header.contains(status))
        XCTAssertTrue(header.contains(last))
        XCTAssertTrue(header.contains(column))
        let old = [field, later, last, column, status].reduce(header) { $0.replacingOccurrences(of: $1, with: "") } + "\n_Static_assert(sizeof(ZnHostApiV1) == 248, \"old table\");\n"
        try old.write(to: include.appendingPathComponent("znotes_plugin.h"), atomically: true, encoding: .utf8)
        try install(try Fixture.build(include: include, in: root))
        let d = doc("abc")
        let inst = try start("dev.znotes.fixture", "es")
        XCTAssertEqual(try title(inst, "upper"), "Uppercase")
        d.selection = PluginSelection(kind: .linear, ranges: [NSRange(location: 0, length: 3)])
        XCTAssertEqual(runtime.runCommand(pluginID: inst.id, commandID: "upper"), ZnStatus(ZN_OK))
        XCTAssertEqual(d.text, "ABC")
    }

    // MARK: Texts of a manifest

    func testLocalizedText() throws {
        func text(_ json: String, _ language: String) throws -> String {
            let t = try JSONDecoder().decode(LocalizedText.self, from: Data(json.utf8))
            XCTAssertEqual(try JSONDecoder().decode(LocalizedText.self, from: JSONEncoder().encode(t)), t)
            return t.value(LanguageTag(language)!)
        }
        XCTAssertEqual(try text(#""X""#, "es"), "X")
        let many = #"{"ru": "р", "en": "e", "pt_br": "b", "pt": "p", "de": "", "comment": "?"}"#
        for (language, expected) in ["ru": "р", "ru-UA": "р", "en-GB": "e", "pt-BR": "b", "pt-PT": "p", "de": "e", "fr": "e"] {
            XCTAssertEqual(try text(many, language), expected, language)
        }
        XCTAssertEqual(try text(#"{"ru": "р"}"#, "en"), "р", "without English, what there is")
        XCTAssertEqual(try text(#"{"it": "i", "de": "d"}"#, "es"), "d", "always the same one")
        XCTAssertEqual(try text("{}", "es"), "")
        XCTAssertThrowsError(try text(#"{"ru": 1}"#, "ru"))
    }
}
