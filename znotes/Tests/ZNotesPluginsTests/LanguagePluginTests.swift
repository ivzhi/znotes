import Foundation
import XCTest
@testable import ZNotesCore
@testable import ZNotesPlugins

/// Language plugins: two files, no code. Installing them, choosing one, damaged ones.
final class LanguagePluginTests: PluginTestCase {
    private let german = LanguageTag("de")!

    private func strings(_ file: String) -> String {
        #"{"format": 1, "strings": {"znotes": {"File": {"ru": "Файл", "text": "\#(file)"}}}}"#
    }

    private func folder(_ language: String = "de", id: String? = nil, version: String = "1.0.0", file: String = "Datei",
                        files: [String: String] = [:]) throws -> URL {
        let f = root.appendingPathComponent("src-\(UUID().uuidString)")
        let idField = id.map { #""id": "\#($0)", "# } ?? ""
        let all = ["plugin.json": #"{"type": "language", \#(idField)"language": "\#(language)", "name": "X", "version": "\#(version)"}"#,
                   "strings.json": strings(file)].merging(files) { $1 }
        for (name, content) in all {
            let url = f.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url)
        }
        return f
    }

    private func addBuiltin(_ language: String, id: String, file: String) throws {
        let dir = root.appendingPathComponent("builtin")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try folder(language, id: id, file: file), to: dir.appendingPathComponent(id))
        makeRuntime()
    }

    private func choose(_ wanted: String...) -> PluginStore.LanguageChoice {
        // A new store, as at the next launch.
        PluginStore(root: store.root, builtinRoot: store.builtinRoot).chooseLanguage {
            LanguageTag.choose(preferred: wanted.map { LanguageTag($0)! }, available: $0)
        }
    }

    private func setting(_ code: String, system: String) -> String {
        PluginStore(root: store.root, builtinRoot: store.builtinRoot).chooseLanguage {
            InterfaceLanguage.resolve(setting: code, environment: nil, preferred: [LanguageTag(system)!], available: $0)
        }.language.code
    }

    private func write(_ text: String, to name: String, of id: String) throws {
        try Data(text.utf8).write(to: store.directory(of: XCTUnwrap(store.record(id))).appendingPathComponent(name))
    }

    // MARK: Manifest

    func testManifest() throws {
        let m = try ManifestValidator.read(folder: folder("pt_br"))
        XCTAssertEqual(m.language?.code, "pt-BR")
        XCTAssertEqual(m.id, "lang.pt-br")
        XCTAssertEqual(m.permissions, [])
        XCTAssertEqual(try JSONDecoder().decode(PluginManifest.self, from: JSONEncoder().encode(m)), m)
        XCTAssertEqual(try ManifestValidator.read(folder: folder(id: "org.example.de")).id, "org.example.de")
    }

    func testFoldersThatAreNotLanguagePlugins() throws {
        let manifest = { (fields: String) in ["plugin.json": #"{"name": "X", "version": "1.0.0"\#(fields)}"#] }
        let cases: [([String: String], PluginError)] = [
            (manifest(#", "type": "theme""#), .unknownType("theme")),
            (manifest(#", "type": "language""#), .manifestKeyMissing("language")),
            (manifest(#", "type": "language", "language": "Deutsch""#), .invalidLanguage("Deutsch")),
            (manifest(#", "type": "language", "language": "de", "id": "../x""#), .invalidID("../x")),
            (["strings.json": "{"], .stringsInvalid("The given data was not valid JSON.")),
            (["strings.json": #"{"format": 9}"#], .unknownStringsFormat(9)),
            (["strings.json": String(repeating: " ", count: 4 << 20 | 1)], .fileTooLarge("strings.json")),
        ]
        for (files, expected) in cases {
            XCTAssertThrowsError(try store.inspect(folder(files: files))) { XCTAssertEqual($0 as? PluginError, expected) }
        }
        let without = try folder()
        try FileManager.default.removeItem(at: without.appendingPathComponent("strings.json"))
        XCTAssertThrowsError(try store.inspect(without)) { XCTAssertEqual($0 as? PluginError, .stringsMissing) }
        try FileManager.default.createSymbolicLink(atPath: without.appendingPathComponent("strings.json").path, withDestinationPath: "/etc/hosts")
        XCTAssertThrowsError(try store.inspect(without)) { XCTAssertEqual($0 as? PluginError, .symlinkInPlugin("strings.json")) }
        XCTAssertTrue(store.records.isEmpty)
    }

    // MARK: Install (AC-12, AC-14)

    func testOnlyTheTwoFilesAreInstalledAndNothingCanBeRun() throws {
        let source = try folder(files: ["evil.dylib": "x", "bin/run.sh": "#!/bin/sh", "README.md": "x"])
        for name in ["strings.json", "bin/run.sh"] {
            XCTAssertEqual(chmod(source.appendingPathComponent(name).path, 0o755), 0)
        }
        let quarantine = "0081;00000000;Safari;"
        XCTAssertEqual(setxattr(source.appendingPathComponent("strings.json").path, PluginStore.quarantineAttribute, quarantine, quarantine.utf8.count, 0, 0), 0)
        let candidate = try store.inspect(source)
        XCTAssertFalse(candidate.quarantined, "no warning about code")
        XCTAssertEqual(candidate.manifest.permissions, [])
        let dir = store.directory(of: try store.install(candidate, stripQuarantine: false))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["plugin.json", "strings.json"])
        for name in ["plugin.json", "strings.json"] {
            let path = dir.appendingPathComponent(name).path
            XCTAssertFalse(FileManager.default.isExecutableFile(atPath: path))
            XCTAssertFalse(PluginStore.hasQuarantine(path))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.root.path).sorted(), ["lang.de", "state.json"])
    }

    func testFolderChangedAfterTheQuestion() throws {
        let source = try folder()
        let candidate = try store.inspect(source)
        try Data("{".utf8).write(to: source.appendingPathComponent("strings.json"))
        XCTAssertThrowsError(try store.install(candidate, stripQuarantine: false))
        XCTAssertNil(store.record("lang.de"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.root.path), [])
    }

    func testInstallUpdateRemove() throws {
        let source = try folder()
        try install(source)
        XCTAssertEqual(choose("de-AT", "ru").language, german)
        XCTAssertEqual(choose("de").catalog?.entries["File"], .text("Datei"))
        try Data(strings("Akte").utf8).write(to: source.appendingPathComponent("strings.json"))
        XCTAssertEqual(try store.inspect(source).replaces, "lang.de")
        try install(source)
        XCTAssertEqual(choose("de").catalog?.entries["File"], .text("Akte"))
        store.setEnabled("lang.de", false)
        XCTAssertEqual(choose("de", "ru").language, .russian)
        store.setEnabled("lang.de", true)
        XCTAssertEqual(choose("de", "ru").language, german)
        store.uninstall("lang.de")
        XCTAssertEqual(choose("de").language, .english)
        XCTAssertNil(choose("de").catalog)
    }

    /// Nothing is loaded: a language plugin is never seen by the code that runs plugins.
    func testRuntimeDoesNotLoadIt() throws {
        try install(try folder())
        let loaded = PluginLoader.dlopenCount
        runtime.loadEnabledPlugins()
        XCTAssertThrowsError(try runtime.enable("lang.de"))
        XCTAssertTrue(runtime.instances.isEmpty)
        XCTAssertTrue(runtime.loadErrors.isEmpty)
        XCTAssertEqual(PluginLoader.dlopenCount, loaded)
        XCTAssertEqual(store.record("lang.de")?.enabled, true)
    }

    // MARK: Damaged (AC-11)

    func testDamagedPluginIsSkippedAndKeepsItsPlace() throws {
        try install(try folder())
        let good = strings("Datei")
        for (name, text, error) in [
            ("strings.json", "{", PluginError.stringsInvalid("The given data was not valid JSON.")),
            ("strings.json", #"{"format": 1, "strings": 5}"#, nil),
            ("plugin.json", "{", nil),
            ("plugin.json", #"{"type": "language", "language": "fr", "name": "X", "version": "1.0.0"}"#, .invalidLanguage("fr")),
        ] as [(String, String, PluginError?)] {
            let id = "lang.de"
            let before = try String(contentsOf: store.directory(of: XCTUnwrap(store.record(id))).appendingPathComponent(name), encoding: .utf8)
            try write(text, to: name, of: id)
            let choice = choose("de", "ru")
            XCTAssertEqual(choice.language, .russian, text)
            XCTAssertNotNil(choice.broken[id], text)
            if let error { XCTAssertEqual(choice.broken[id], error) }
            guard case .broken? = store.languageStatuses()[id] else { return XCTFail(text) }
            XCTAssertEqual(store.record(id)?.enabled, true, "it works again when the files do")
            try write(before, to: name, of: id)
        }
        XCTAssertEqual(choose("de").catalog?.entries["File"], .text("Datei"))
        XCTAssertFalse(good.isEmpty)
    }

    func testAnotherPluginStandsInForADamagedOne() throws {
        try install(try folder(id: "a.de", file: "A"))
        try install(try folder(id: "b.de", file: "B"))
        XCTAssertEqual(choose("de").plugin?.id, "a.de")
        XCTAssertEqual(store.languageStatuses(), ["a.de": .active, "b.de": .overridden(by: "a.de")])
        try write("{", to: "strings.json", of: "a.de")
        XCTAssertEqual(choose("de").plugin?.id, "b.de")
        XCTAssertEqual(store.languageStatuses()["b.de"], .active)
    }

    // MARK: Two plugins of one language (AC-31), languages in the code

    func testBuiltinBeforeInstalled() throws {
        try addBuiltin("es", id: "dev.znotes.lang.es", file: "Archivo")
        try install(try folder("es", file: "Fichero"))
        XCTAssertEqual(choose("es-MX").catalog?.entries["File"], .text("Archivo"))
        XCTAssertEqual(store.languageStatuses(), ["dev.znotes.lang.es": .active, "lang.es": .overridden(by: "dev.znotes.lang.es")])
        store.setEnabled("dev.znotes.lang.es", false)
        XCTAssertEqual(choose("es").catalog?.entries["File"], .text("Fichero"))
        XCTAssertEqual(store.languageStatuses(), ["dev.znotes.lang.es": .off, "lang.es": .active])
        store.uninstall("dev.znotes.lang.es")
        XCTAssertNotNil(store.record("dev.znotes.lang.es"), "a built-in one stays")
        XCTAssertThrowsError(try store.inspect(folder("es", id: "dev.znotes.lang.es"))) {
            XCTAssertEqual($0 as? PluginError, .builtinConflict("dev.znotes.lang.es"))
        }
    }

    func testRussianAndEnglishAreNotReplacedAndRegionsAreLanguages() throws {
        let base = ["ru", "en", "en-US", "en-GB", "ru-RU", "eng", "rus", "eng-US"]
        for code in base + ["es-MX", "es"] { try install(try folder(code)) }
        let statuses = store.languageStatuses()
        for code in base {
            XCTAssertEqual(statuses["lang.\(code.lowercased())"], .base, code)
            XCTAssertNil(choose(code).plugin, code)
        }
        XCTAssertEqual(Set(store.languageProviders().keys.map(\.code)), ["es", "es-MX"])
        XCTAssertEqual(["en-GB", "en-US", "ru-RU", "es-MX", "es-AR"].map { choose($0).language.code }, ["en", "en", "ru", "es-MX", "es"])
        XCTAssertEqual(setting("en-US", system: "ru-RU"), "ru", "not to be chosen in the settings either")
    }

    func testLanguageOfZnotesGoesBeforeAnInstalledRegion() throws {
        try addBuiltin("es", id: "dev.znotes.lang.es", file: "Archivo")
        try install(try folder("es-MX"))
        try install(try folder("de"))
        XCTAssertEqual(choose("es-MX").language.code, "es")
        XCTAssertEqual(choose("de", "ru").language, german, "the order of macOS is the first thing")
        XCTAssertEqual(setting("es-MX", system: "en"), "es-MX")
        store.setEnabled("dev.znotes.lang.es", false)
        XCTAssertEqual(choose("es-MX").language.code, "es-MX")
    }

    func testOnlyCatalogsOfBuiltinPluginsAreOwn() throws {
        try addBuiltin("es", id: "dev.znotes.lang.es", file: "Archivo")
        try install(try folder("es"))
        XCTAssertEqual(choose("es").catalog?.isOwn, true)
        store.setEnabled("dev.znotes.lang.es", false)
        XCTAssertEqual(choose("es").plugin?.id, "lang.es")
        XCTAssertEqual(choose("es").catalog?.isOwn, false)
    }

    func testVeryLongCode() throws {
        let long = "de" + String(repeating: "-a", count: 30_000)
        XCTAssertThrowsError(try store.inspect(folder(files: ["plugin.json": #"{"type": "language", "language": "\#(long)", "name": "X", "version": "1.0.0"}"#]))) {
            XCTAssertEqual($0 as? PluginError, .invalidLanguage(long))
            XCTAssertLessThan(($0 as! PluginError).message.text(in: .english).count, 100)
        }
    }
}
