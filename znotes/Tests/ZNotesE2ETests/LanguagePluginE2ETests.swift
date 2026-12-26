import Foundation
import XCTest

/// End-to-end: a language that is not in znotes comes from a folder with two files.
final class LanguagePluginE2ETests: LanguageE2ECase {
    private let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var template: URL { packageRoot.appendingPathComponent("plugins/lang-template") }
    private var german: String { packageRoot.appendingPathComponent("Tests/Fixtures/lang-de").path }

    /// Runs the steps to the end; returns what `pluginState` and `dump` say after them.
    private func run(system: String, _ steps: [[String: Any]], answer: String = "second", env: [String: String] = [:],
                     file: StaticString = #filePath, line: UInt = #line) throws -> (state: [String: Any], dump: [String: Any]) {
        let id = UUID().uuidString.prefix(6)
        let app = try launch(system: system, steps + [["op": "pluginState", "path": path("s-\(id)")], ["op": "dump", "path": path("d-\(id)")], ["op": "quit"]],
                             env: ["ZNOTES_TEST_ALERT_ANSWER": answer, "ZNOTES_BUILTIN_PLUGINS_DIR": path("builtin"),
                                   "ZNOTES_LANG_TEMPLATE_DIR": template.path].merging(env) { $1 })
        let result = try (dump("s-\(id)", file: file, line: line), dump("d-\(id)", file: file, line: line))
        XCTAssertTrue(wait { !app.isRunning }, file: file, line: line)
        return result
    }

    private func shown(_ r: (state: [String: Any], dump: [String: Any])) -> [String] {
        [r.dump["language"] as? String ?? "", tabs(r.dump).first?["title"] as? String ?? ""]
    }

    private func plugin(_ r: (state: [String: Any], dump: [String: Any]), _ id: String) -> [String: Any] {
        (r.state["plugins"] as? [[String: Any]])?.first { $0["id"] as? String == id } ?? [:]
    }

    private func details(_ r: (state: [String: Any], dump: [String: Any]), _ id: String) -> String {
        (plugin(r, id)["details"] as? [String] ?? []).joined(separator: "\n")
    }

    private func languages(_ r: (state: [String: Any], dump: [String: Any])) -> [String] {
        (r.state["languages"] as? [[String]] ?? []).map { $0[1] }
    }

    private func alerts(_ r: (state: [String: Any], dump: [String: Any])) -> [String] { r.dump["alerts"] as? [String] ?? [] }

    private func write(_ folder: String, language: String, id: String? = nil, name: String, untitled: String) throws {
        let dir = root.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var manifest = ["type": "language", "language": language, "name": name, "version": "1.0.0"]
        manifest["id"] = id
        try JSONSerialization.data(withJSONObject: manifest).write(to: dir.appendingPathComponent("plugin.json"))
        let strings: [String: Any] = ["format": 1, "strings": ["znotes": ["Untitled {0}": ["ru": "Без имени {0}", "text": untitled + " {0}"]]]]
        try JSONSerialization.data(withJSONObject: strings).write(to: dir.appendingPathComponent("strings.json"))
    }

    /// AC-14: install, choose, reinstall with another text, remove; znotes is started again after every step.
    func testInstallChooseUpdateRemove() throws {
        try write("de", language: "de", name: "Deutsch", untitled: "Unbenannt")
        var r = try run(system: "en", [["op": "installPlugin", "path": path("de")]])
        XCTAssertEqual(languages(r), ["Русский", "English", "Deutsch"])
        XCTAssertEqual(alerts(r), [], "nothing changes for the user yet")
        XCTAssertEqual(plugin(r, "lang.de")["status"] as? String, "enabled")
        XCTAssertEqual(plugin(r, "lang.de")["loaded"] as? Bool, false)
        XCTAssertFalse("\(r.state["menu"] ?? "")".contains("Deutsch"), "not in the menu of plugins")

        r = try run(system: "en", [["op": "language", "name": "de"]])
        XCTAssertEqual(alerts(r), ["restartForLanguage"])
        XCTAssertEqual(shown(r), ["en", "Untitled 1"])
        XCTAssertTrue(details(r, "lang.de").contains("Takes effect after znotes is restarted"))

        try write("de", language: "de", name: "Deutsch", untitled: "Ohne Titel")
        r = try run(system: "en", [["op": "installPlugin", "path": path("de")]])
        XCTAssertEqual(shown(r), ["de", "Unbenannt 1"], "until the restart")
        XCTAssertEqual(alerts(r), [])

        r = try run(system: "en", [["op": "removePlugin", "name": "lang.de"], ["op": "wait", "ms": 100]])
        XCTAssertEqual(shown(r), ["de", "Ohne Titel 1"])
        XCTAssertEqual(alerts(r), ["restartForLanguage"])
        XCTAssertEqual(languages(r), ["Русский", "English"])

        r = try run(system: "en", [])
        XCTAssertEqual(shown(r), ["en", "Untitled 1"])
        XCTAssertEqual(r.dump["languageSetting"] as? String, "de", "the choice is kept")
    }

    /// The language of macOS gets its plugin: znotes offers to restart at once.
    func testPluginForTheLanguageOfMacOS() throws {
        var r = try run(system: "\"de-AT\", ru", [["op": "installPlugin", "path": german], ["op": "wait", "ms": 100]])
        XCTAssertEqual(r.dump["language"] as? String, "ru")
        XCTAssertEqual(alerts(r), ["restartForLanguage"])
        r = try run(system: "\"de-AT\", ru", [])
        XCTAssertEqual(shown(r), ["de", "Unbenannt 1"])
    }

    /// AC-9 and AC-31 on a plugin that is shipped with znotes.
    func testDisablingALanguage() throws {
        let es = "dev.znotes.lang.es"
        try write("builtin/es", language: "es", id: es, name: "Español", untitled: "Sin título")
        XCTAssertEqual(shown(try run(system: "es", [])), ["es", "Sin título 1"])
        // Not chosen and not in use: neither a warning nor a restart.
        var r = try run(system: "en", [["op": "disablePlugin", "name": es], ["op": "enablePlugin", "name": es]])
        XCTAssertEqual(alerts(r), [])

        for (system, setting) in [("de", "es"), ("es", "system")] {
            try Data(#"{"settingsVersion":1,"language":"\#(setting)"}"#.utf8).write(to: settings)
            r = try run(system: system, [["op": "disablePlugin", "name": es]])
            XCTAssertEqual(alerts(r), ["languagePluginOff"])
            XCTAssertEqual(plugin(r, es)["enabled"] as? Bool, true, "the answer was “Cancel”")

            r = try run(system: system, [["op": "disablePlugin", "name": es], ["op": "wait", "ms": 100]], answer: "first,restartForLanguage=second")
            XCTAssertEqual(alerts(r), ["languagePluginOff", "restartForLanguage"])
            XCTAssertEqual(shown(r), ["es", "Sin título 1"], "until the restart")
            r = try run(system: system, [])
            XCTAssertEqual(shown(r), ["en", "Untitled 1"])
            XCTAssertEqual(r.dump["languageSetting"] as? String, setting)

            r = try run(system: system, [["op": "enablePlugin", "name": es], ["op": "wait", "ms": 100]])
            XCTAssertEqual(alerts(r), ["restartForLanguage"])
            XCTAssertEqual(shown(try run(system: system, [])), ["es", "Sin título 1"])
        }

        try write("my-es", language: "es", name: "Mi español", untitled: "Nuevo")
        r = try run(system: "es", [["op": "installPlugin", "path": path("my-es")]])
        XCTAssertEqual(plugin(r, "lang.es")["status"] as? String, "not in use")
        XCTAssertTrue(details(r, "lang.es").contains("“Español” (\(es)) is used"), details(r, "lang.es"))
        XCTAssertEqual(shown(try run(system: "es", [["op": "disablePlugin", "name": es]], answer: "first")), ["es", "Sin título 1"])
        r = try run(system: "es", [])
        XCTAssertEqual(shown(r), ["es", "Nuevo 1"])
        XCTAssertEqual(plugin(r, "lang.es")["status"] as? String, "enabled")
        XCTAssertEqual(languages(r).last, "Mi español")
    }

    private func texts(_ steps: [[String: Any]], env: [String: String]) throws -> [[String: String]] {
        let app = try launch(system: "en", steps + [["op": "ui-open"], ["op": "ui-texts", "path": path("ui.json")], ["op": "quit"]], env: env)
        var out: [[String: String]] = []
        XCTAssertTrue(wait(60) { !app.isRunning })
        out = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("ui.json"))) as? [[String: String]])
        return out
    }

    /// AC-10: no translation, an empty one, one without the value, and one znotes has no text for.
    func testIncompleteTranslation() throws {
        let r = try run(system: "en", [["op": "installPlugin", "path": german], ["op": "language", "name": "de"]])
        XCTAssertTrue(details(r, "lang.de").contains("The translation is incomplete"), details(r, "lang.de"))
        XCTAssertTrue(details(r, "lang.de").contains("  • File not found: {0}"), details(r, "lang.de"))
        let shown = Set(try texts([["op": "open", "path": path("no such file")]], env: [:]).compactMap { $0["text"] })
        for text in ["Datei", "Einstellungen", "Wie im System", "Edit", "Plugins"] { XCTAssertTrue(shown.contains(text), text) }
        for text in ["File", "Überflüssig", "Datei nicht gefunden"] { XCTAssertFalse(shown.contains(text), text) }
    }

    /// AC-28: the template saved from the manager, with the code, the name and two texts filled in.
    func testSavedTemplateBecomesALanguage() throws {
        _ = try run(system: "en", [["op": "saveTemplate", "path": path("mine")]])
        let manifest = root.appendingPathComponent("mine/plugin.json"), strings = root.appendingPathComponent("mine/strings.json")
        XCTAssertEqual(try Data(contentsOf: strings), try Data(contentsOf: template.appendingPathComponent("strings.json")))
        func edit(_ file: URL, _ replacements: [(String, String)]) throws {
            var text = try String(contentsOf: file, encoding: .utf8)
            for (old, new) in replacements {
                let range = try XCTUnwrap(text.range(of: old), old)
                text.replaceSubrange(range, with: new)
            }
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        try edit(manifest, [(#""xx""#, #""nl""#), ("Language name", "Nederlands")])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: strings)) as? [String: Any])
        var sections = try XCTUnwrap(json["strings"] as? [String: [String: [String: Any]]])
        for (key, text) in ["Untitled {0}": "Naamloos {0}", "Settings…": "Instellingen…"] {
            XCTAssertNotNil(sections["znotes"]?[key], key)
            sections["znotes"]?[key]?["text"] = text
        }
        json["strings"] = sections
        try JSONSerialization.data(withJSONObject: json).write(to: strings)

        _ = try run(system: "en", [["op": "installPlugin", "path": path("mine")], ["op": "language", "name": "nl"]])
        let r = try run(system: "en", [])
        XCTAssertEqual(shown(r), ["nl", "Naamloos 1"])
        XCTAssertEqual(languages(r), ["Русский", "English", "Nederlands"])
        XCTAssertTrue(details(r, "lang.nl").contains("texts translated: 2 of "), details(r, "lang.nl"))
        XCTAssertFalse(details(r, "lang.nl").contains("• Settings…"))
    }

    /// The question about a plugin with code, while an installed translation that has all of its texts is in use.
    func testQuestionsAboutPluginsAreInTheLanguagesOfZnotes() throws {
        let strings: [String: Any] = ["format": 1, "strings": ["znotes": [
            "Install": ["text": "X Installieren"], "Install plugin “{0}”?": ["text": "X {0}"],
            "The plugin runs with your permissions; there is no isolation. Install only plugins you trust.": ["text": "X"],
            "Settings": ["text": "Einstellungen"],
        ]]]
        try write("de", language: "de", name: "Deutsch", untitled: "Unbenannt")
        try JSONSerialization.data(withJSONObject: strings).write(to: root.appendingPathComponent("de/strings.json"))
        let plugin = root.appendingPathComponent("native")
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        try Data(#"{"id": "org.example.x", "name": "Words", "version": "1.0.0", "api_version": 1, "library": "libx.dylib", "permissions": ["network"]}"#.utf8)
            .write(to: plugin.appendingPathComponent("plugin.json"))
        try Data("x".utf8).write(to: plugin.appendingPathComponent("libx.dylib"))

        _ = try run(system: "en", [["op": "installPlugin", "path": path("de")], ["op": "language", "name": "de"]])
        let all = try texts([["op": "askToInstallPlugin", "path": plugin.path]], env: [:])
        let shown = all.compactMap { $0["text"] }
        XCTAssertTrue(shown.contains("Einstellungen"), "the translation is in use")
        XCTAssertTrue(shown.contains("Install plugin “Words”?"))
        XCTAssertTrue(shown.contains { $0.hasPrefix("The plugin runs with your permissions; there is no isolation.") && $0.contains("• access the network") })
        XCTAssertFalse(shown.contains { $0.hasPrefix("X") })
    }

    /// AC-11.
    func testDamagedPlugin() throws {
        _ = try run(system: "en", [["op": "installPlugin", "path": german], ["op": "language", "name": "de"]])
        let dir = root.appendingPathComponent("support/plugins/lang.de/1.0.0-1")
        for name in ["strings.json", "plugin.json"] {
            let file = dir.appendingPathComponent(name)
            let good = try Data(contentsOf: file)
            try Data("{".utf8).write(to: file)
            var r = try run(system: "ru", [])
            XCTAssertEqual(shown(r), ["ru", "Без имени 1"])
            XCTAssertEqual(plugin(r, "lang.de")["status"] as? String, "ошибка")
            XCTAssertTrue(details(r, "lang.de").contains("Ошибка: \(name) не читается"), details(r, "lang.de"))
            XCTAssertEqual(languages(r), ["Русский", "English"])
            try good.write(to: file)
            r = try run(system: "ru", [])
            XCTAssertEqual(shown(r), ["de", "Unbenannt 1"], "the choice works again")
        }
    }

    /// AC-30: texts of the built-in Markdown plugin, also those it asks for while it works.
    func testMarkdownPluginInTheLanguageOfThePlugin() throws {
        let dist = packageRoot.appendingPathComponent("plugins/markdown/dist/dev.znotes.markdown")
        guard FileManager.default.fileExists(atPath: dist.path) else {
            if ProcessInfo.processInfo.environment["ZNOTES_RUST_REQUIRED"] == "1" { XCTFail("the Markdown plugin is not built") }
            throw XCTSkip("the Markdown plugin is not built (plugins/markdown/build.sh)")
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("builtin"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: dist, to: root.appendingPathComponent("builtin/dev.znotes.markdown"))
        try Data("# x".utf8).write(to: root.appendingPathComponent("a.md"))
        _ = try run(system: "en", [["op": "installPlugin", "path": german]])
        let r = try run(system: "de", [["op": "open", "path": path("a.md")], ["op": "wait", "ms": 200]])
        let titles = (r.state["toolbar"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }
        XCTAssertTrue(Set(["Quelltext", "Geteilt"]).isSubset(of: titles), "\(titles)")
    }

    /// Every text of znotes comes from the language plugin. In the pseudo-language all of them are marked, so a text
    /// without a mark went around `L`; it must be something that is not translated.
    func testPseudoLanguageFindsEveryText() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", "-B", packageRoot.appendingPathComponent("scripts/l10n.py").path, "pseudo", path("pseudo")]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let r = try run(system: "en", [["op": "installPlugin", "path": path("pseudo")]])
        XCTAssertEqual(plugin(r, "lang.qps-ploc")["status"] as? String, "enabled")
        XCTAssertFalse(details(r, "lang.qps-ploc").contains("incomplete"), details(r, "lang.qps-ploc"))

        let all = try texts([["op": "type", "text": "РџСЂРёРІРµС‚"]], env: ["ZNOTES_LANG": "qps-Ploc"])
        // Every window of AC-8 was there.
        for window in ["Settings", "Plugins", "Fix Text Encoding", "Regular Expression Editor", "Date Calculator"] {
            XCTAssertTrue(all.contains { $0["place"]!.hasSuffix(" title") && $0["text"]!.hasPrefix("⟦" + window) }, window)
        }
        XCTAssertTrue(all.contains { $0["place"]!.contains("FindBar") })

        let data = [
            #"^(UTF-(8|16 [LB]E)|Windows-125[12]|KOI8-R|CP866|Mac Cyrillic|ISO-8859-[15]|LF|CRLF|CR)( BOM)?$"#, // names of encodings
            #"^(znotes|OK|Aa|Base64|Tab|/.*|id: .*|https?:.*)$"#,
            #"^(Русский|English)$"#, // languages are written in themselves
            #"^(C / C\+\+ / Objective-C|Go|HTML|JSON|Java / Kotlin|JavaScript|Python|Rust|SQL|Shell|Swift|TypeScript|YAML / TOML)$"#, // programming languages
            #"^(Solarized|Nord|#[0-9A-F]{6}|Aa( Aa){7})$"#, // a color scheme, colors and their samples
            #"^(РџСЂРёРІРµС‚|Привет)$"#, // the document and its preview
        ].map { try! NSRegularExpression(pattern: $0) }
        // What macOS adds to the menus, and other programs.
        let system = ["main menu › NSMenuItem › AutoFill", "submenuAction:", "startDictation:", "orderFrontCharacterPalette:",
                      "selectExternalTerminal:"]
        func unmarked(_ text: String) -> String {
            var text = text
            while let r = text.range(of: "⟦[^⟦⟧]*⟧", options: .regularExpression) { text.removeSubrange(r) }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var missed = Set<String>()
        for item in all {
            let place = item["place"]!, rest = unmarked(item["text"]!)
            guard item["font"] == nil, rest.range(of: #"\p{L}{2}"#, options: .regularExpression) != nil,
                  !system.contains(where: place.contains) else { continue }
            let range = NSRange(rest.startIndex..., in: rest)
            if !data.contains(where: { $0.firstMatch(in: rest, range: range) != nil }) { missed.insert("“\(rest)” in \(place)") }
        }
        XCTAssertEqual(missed.sorted(), [])
        XCTAssertGreaterThan(all.filter { $0["text"]!.contains("⟦") }.count, 200)
    }
}
