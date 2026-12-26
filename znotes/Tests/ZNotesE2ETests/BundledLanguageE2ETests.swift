import Foundation
import XCTest

/// End-to-end: the languages that come with znotes, as plugins/lang-* has them. Whether a text is translated at all is
/// checked by scripts/l10n.py.
final class BundledLanguageE2ETests: LanguageE2ECase {
    private struct Language {
        var code: String, name: String, untitled: String
        /// Languages of macOS that lead to it.
        var system: [String]
    }

    private let languages = [
        Language(code: "es", name: "Español", untitled: "Sin título 1", system: ["es", "es-MX", "es-419"]),
        Language(code: "pt-BR", name: "Português (Brasil)", untitled: "Sem título 1", system: ["pt-BR", "pt"]),
        Language(code: "pt-PT", name: "Português (Portugal)", untitled: "Sem título 1", system: ["pt-PT", "pt-AO"]),
    ]
    private let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func json(_ name: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(name)))
    }

    /// Opens every window in each language; returns what `ui-texts` or `ui-clipped` found.
    /// One app after another: started at once they slow each other down, and on a busy machine all of them took longer than
    /// the time that is enough for each.
    private func windows(_ op: String, in codes: [String]) throws -> [String: [[String: String]]] {
        let plugins = try builtinPlugins(markdown: true)
        try Data("# x".utf8).write(to: root.appendingPathComponent("a.md"))
        // The hint of the replacement field is longer in the search with regular expressions.
        let find: [[String: Any]] = op == "ui-clipped" ? [["op": "find", "path": "x", "text": "", "flags": ["regex"]]] : []
        for code in codes {
            let app = try launch(system: "en", [["op": "open", "path": path("a.md")], ["op": "new"], ["op": "type", "text": "РџСЂРёРІРµС‚"]] + find + [["op": "ui-open"],
                                  ["op": "ui-texts", "path": path("all-\(code)")], ["op": op, "path": path("ui-\(code)")], ["op": "quit"]],
                                 env: ["ZNOTES_LANG": code, "ZNOTES_BUILTIN_PLUGINS_DIR": plugins, "ZNOTES_SUPPORT_DIR": path("support-\(code)")])
            XCTAssertTrue(wait(60) { !app.isRunning }, code)
        }
        return try Dictionary(uniqueKeysWithValues: codes.map { ($0, try XCTUnwrap(json("ui-\($0)") as? [[String: String]], $0)) })
    }

    /// AC-1, AC-13.
    func testBuiltInAndOnFromTheStart() throws {
        let env = ["ZNOTES_BUILTIN_PLUGINS_DIR": try builtinPlugins(), "ZNOTES_LANG_TEMPLATE_DIR": packageRoot.appendingPathComponent("plugins/lang-template").path,
                   "ZNOTES_TEST_ALERT_ANSWER": "first,restartForLanguage=second"]
        for l in languages {
            for system in l.system { XCTAssertEqual(try language(system: "\"\(system)\"", env: env), [l.code, l.untitled], system) }
            let id = "dev.znotes.lang.\(l.code.lowercased())"
            func plugin(_ name: String, _ steps: [[String: Any]]) throws -> (record: [String: Any], languages: [[String]]) {
                let app = try launch(system: "en", steps + [["op": "pluginState", "path": path(name)], ["op": "quit"]], env: env)
                let state = try dump(name)
                XCTAssertTrue(wait { !app.isRunning })
                let record = (state["plugins"] as? [[String: Any]])?.first { $0["id"] as? String == id }
                return (try XCTUnwrap(record, name), state["languages"] as? [[String]] ?? [])
            }
            var r = try plugin("on-\(l.code)", [["op": "removePlugin", "name": id]])
            XCTAssertEqual(r.record["enabled"] as? Bool, true, "it cannot be removed")
            XCTAssertTrue(r.languages.contains { $0.last == l.name }, "\(r.languages)")
            XCTAssertFalse("\(r.record["details"] ?? "")".contains("incomplete"), "\(r.record["details"] ?? "")")
            r = try plugin("off-\(l.code)", [["op": "disablePlugin", "name": id]])
            XCTAssertEqual(r.record["enabled"] as? Bool, false)
            XCTAssertFalse(r.languages.contains { $0.last == l.name })
            r = try plugin("again-\(l.code)", [["op": "enablePlugin", "name": id]])
            XCTAssertEqual(r.record["enabled"] as? Bool, true)
        }
    }

    /// The Portuguese that macOS asks for is off: the other one, not the next language of macOS.
    func testOnePortugueseInsteadOfTheOther() throws {
        let plugins = try builtinPlugins()
        for (off, other) in [("pt-PT", "pt-BR"), ("pt-BR", "pt-PT")] {
            let env = ["ZNOTES_BUILTIN_PLUGINS_DIR": plugins, "ZNOTES_SUPPORT_DIR": path("without-\(off)"), "ZNOTES_TEST_ALERT_ANSWER": "first,restartForLanguage=second"]
            let app = try launch(system: "en", [["op": "disablePlugin", "name": "dev.znotes.lang.\(off.lowercased())"], ["op": "quit"]], env: env)
            XCTAssertTrue(wait { !app.isRunning })
            XCTAssertEqual(try language(system: "\"\(off)\", \"ru\"", env: env), [other, "Sem título 1"], "without \(off)")
        }
    }

    /// AC-8, AC-17, AC-26: nothing in the windows and menus is Russian or English, and the shortcuts are the same.
    func testEveryTextIsInTheLanguage() throws {
        let all = try windows("ui-texts", in: ["en"] + languages.map(\.code))
        func shortcuts(_ code: String) -> [String] { all[code]!.compactMap { $0["key"] }.sorted() }
        XCTAssertGreaterThan(shortcuts("en").count, 50)

        for l in languages {
            XCTAssertEqual(shortcuts(l.code), shortcuts("en"), l.code)
            let file = packageRoot.appendingPathComponent("plugins/lang-\(l.code.lowercased())/strings.json")
            let strings = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?["strings"] as? [String: [String: [String: Any]]])
            var english = Set<String>(), translated = Set<String>()
            for (key, entry) in strings.values.joined() {
                english.insert(key.hasPrefix("@") ? String(key[key.index(after: key.firstIndex(of: ":")!)...]) : key)
                if let forms = entry["forms"] as? [String: String] { translated.formUnion(forms.values); continue }
                translated.insert(try XCTUnwrap(entry["text"] as? String, key))
            }
            let shown = all[l.code]!
            // The same in both languages: "Terminal", "Error".
            let left = shown.filter { !$0["place"]!.hasSuffix("setLanguage:") /* Go is a programming language */ && english.contains($0["text"]!) && !translated.contains($0["text"]!) }
            XCTAssertEqual(left.map { "“\($0["text"]!)” in \($0["place"]!)" }, [], l.code)
            let russian = shown.filter { $0["text"]!.range(of: "[а-яё]", options: [.regularExpression, .caseInsensitive]) != nil }.map { $0["text"]! }
            XCTAssertEqual(Set(russian).subtracting(["Русский", "РџСЂРёРІРµС‚", "Привет"]), [], l.code)
            let texts = Set(shown.map { $0["text"]! })
            XCTAssertGreaterThan(texts.intersection(translated).count, 150, l.code)
            for key in ["Split", "Source"] {
                let title = try XCTUnwrap(strings["dev.znotes.markdown"]?[key]?["text"] as? String)
                XCTAssertTrue(texts.contains(title), "\(title) of the Markdown plugin")
            }
            for window in ["Settings", "Plugins", "Fix Text Encoding", "Regular Expression Editor", "Date Calculator"] {
                let title = try XCTUnwrap(strings["znotes"]?[window]?["text"] as? String)
                XCTAssertTrue(shown.contains { $0["place"]!.hasSuffix(" title") && $0["text"] == title }, title)
            }
        }
    }

    /// AC-21, in the usual and in the smallest size of every window.
    func testTextsFitInTheWindows() throws {
        for (code, clipped) in try windows("ui-clipped", in: ["ru", "en"] + languages.map(\.code)) {
            XCTAssertEqual(clipped.map { "“\($0["text"]!)”: \($0["why"]!), \($0["place"]!)" }, [], code)
        }
    }

    /// AC-20: the region of macOS is Russian. Numbers of the interface follow the language, the document does not.
    func testNumbersFollowTheLanguageAndDocumentsDoNot() throws {
        let text = "iIıİ ß straße ÑANDÚ 1234,5 Ёж\n" + String(repeating: "a", count: 12_345)
        let plugins = try builtinPlugins()
        var texts: [String: String] = [:], statuses: [String: String] = [:]
        for code in ["ru"] + languages.map(\.code) {
            let app = try launch(system: "ru", [["op": "type", "text": text], ["op": "select", "range": [0, 29]], ["op": "action", "name": "makeUpperCase:"],
                                                ["op": "find", "path": "1234,5", "text": "5,4321"], ["op": "action", "name": "replaceAllMatches:"], ["op": "wait", "ms": 300],
                                                ["op": "regex", "text": String(repeating: "a", count: 12_345), "pattern": "a"], ["op": "wait", "ms": 1500],
                                                ["op": "regex-dump", "path": path("r-\(code)")], ["op": "dump", "path": path("d-\(code)")], ["op": "quit"]],
                                 env: ["ZNOTES_LANG": code, "ZNOTES_BUILTIN_PLUGINS_DIR": plugins, "ZNOTES_SUPPORT_DIR": path("support-\(code)")], region: "ru_RU")
            texts[code] = tabs(try dump("d-\(code)")).first?["text"] as? String
            statuses[code] = try dump("r-\(code)")["status"] as? String
            XCTAssertTrue(wait { !app.isRunning })
        }
        XCTAssertNotNil(texts["ru"])
        for (code, number) in ["ru": "12\u{a0}345", "es": "12.345", "pt-BR": "12.345", "pt-PT": "12\u{a0}345"] {
            XCTAssertEqual(texts[code], texts["ru"], code)
            XCTAssertTrue(statuses[code]?.contains(number) == true, "\(code): \(statuses[code] ?? "")")
        }
    }
}
