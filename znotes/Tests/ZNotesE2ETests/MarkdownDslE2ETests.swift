import XCTest

/// Structurizr behind the name `dsl`, which belongs to many languages (IVZH-370): files, blocks and images.
final class MarkdownDslE2ETests: MarkdownTestCase {
    private let shop = """
        workspace {
          model {
            ann = person "Ann"
            shop = softwareSystem "Shop" {
              web = container "Web"
            }
            ann -> web "Buys"
          }
          views {
            systemContext shop around {
              include *
            }
            container shop inside {
              include *
              default
            }
          }
        }

        """
    private let acpi = "/*\n * Intel ACPI Component Architecture\n */\nDefinitionBlock (\"\", \"DSDT\", 2, \"A\", \"B\", 1)\n{\n}\n"
    private let label = "document.querySelector('.diagram .sheet')?.getAttribute('aria-label') ?? 'none'"
    private let error = "document.querySelector('.diagram .bad')?.innerText ?? 'none'"
    private let diagrams = "document.querySelectorAll('.diagram').length"

    private func choose(_ number: Int, in holder: String = ".diagram") -> [String: Any] {
        eval("(s => { s.value = \(number); s.dispatchEvent(new Event('change', { bubbles: true })); return 1 })(document.querySelector('\(holder) select'))", "x")
    }
    private func select(_ location: Int, _ length: Int = 0) -> [String: Any] { ["op": "select", "range": [location, length]] }
    private func type(_ text: String) -> [String: Any] { ["op": "type", "text": text] }
    private func split(_ name: String) -> [String: Any] { uiUntil("panel", has: "\"visible\":true") }
    private func place(_ name: String) -> [String: Any] { ["op": "top-state", "path": path(name)] }
    private func dump(_ name: String) -> [String: Any] { ["op": "dump", "path": path(name)] }
    private func at(_ part: String, in text: String) -> Int { (text as NSString).range(of: part).location }
    private func tab(_ name: String) throws -> [String: Any] {
        let dump = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(name))) as? [String: Any])
        return try XCTUnwrap(((dump["windows"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]])?.last)
    }

    // AC-4, FR-2, FR-25, FR-26, NFR-4: the file is its text and its diagram; the chosen view stays while it is typed in.
    func testAFileOfStructurizr() throws {
        let text = ("\u{feff}// a shop\n\n!const A b\n" + shop).replacingOccurrences(of: "\n", with: "\r\n")
        let url = try file("a.dsl", text), before = try Data(contentsOf: url)
        try launch([open(url), state("\"mode\":\"split\""), until(label, "Контейнеры", timeout: 40),
                    command("mode-wysiwyg"), pause(300), md("asked"), ui("ui"),
                    choose(0), until(label, "Контекст системы"), ["op": "save"], pause(300),
                    select(at("Ann", in: shop) + 24), type("abel"), pause(1000), eval(label, "typed"),
                    command("mode-source"), pause(300), command("mode-split"), until(label, "Контекст системы"),
                    ["op": "action", "name": "undo:"], pause(300), ["op": "save"], pause(500)])
        XCTAssertEqual(try json("asked.md")["mode"] as? String, "split", "a diagram has no formatted text")
        XCTAssertEqual(try pressed("ui"), ["split"])
        XCTAssertTrue(try value("typed").contains("Контекст системы"))
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    // AC-3, FR-3, NFR-4: in any encoding a file of another language is what a text file is, and only what is typed changes.
    func testFilesOfOtherLanguages() throws {
        let card = "#NAME \"Слова\"\r\n\r\nabandon\r\n\t[m1]покидать, оставлять; отказываться[/m]\r\nabate\r\n\t[m1]уменьшать[/m]"
        let files: [(String, String, String.Encoding)] = [
            ("acpi", acpi, .utf8), ("crlf", acpi.replacingOccurrences(of: "\n", with: "\r\n"), .utf8), ("open", String(acpi.dropLast()), .utf8),
            ("lingvo", "\u{feff}" + card, .utf16LittleEndian), ("windows", card, .windowsCP1251), ("empty", "", .utf8),
        ]
        var steps: [[String: Any]] = []
        for (name, text, encoding) in files {
            let data = try XCTUnwrap(text.data(using: encoding))
            for ending in ["dsl", "txt"] {
                let url = root.appendingPathComponent("\(name).\(ending)")
                try data.write(to: url)
                steps += [open(url), pause(400), ui("\(name).\(ending)"), command("mode-split"), command("bold"), command("mode-next"), pause(200),
                          select(0), type("z"), pause(700), ui("\(name).\(ending).after"), ["op": "save"], pause(200)]
            }
        }
        // What the plugin would keep with a tab, and what the next start shows.
        try launch(steps + [["op": "session-wait"], ui("last")])
        for (name, text, encoding) in files {
            let typed = text.hasPrefix("\u{feff}") ? "\u{feff}z" + text.dropFirst() : "z" + text
            let wanted = try XCTUnwrap(typed.data(using: encoding))
            for ending in ["dsl", "txt"] {
                let what = "\(name).\(ending)"
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(what)), wanted, what)
                for moment in [what, what + ".after"] {
                    XCTAssertEqual(try toolbar(moment), [], moment)
                    XCTAssertEqual(try json(moment + ".ui")["toolbarVisible"] as? Bool, false, moment)
                    XCTAssertNotEqual((try json(moment + ".ui")["panel"] as? [String: Any])?["visible"] as? Bool, true, moment)
                }
            }
        }
    }

    // AC-19 for a file: the word appears, is broken and comes back. The cursor and the lines on the screen stay.
    func testTheWordAppearsWhileTyping() throws {
        let remarks = (0..<200).map { "// \($0)\n" }.joined(), text = remarks + shop.replacingOccurrences(of: "workspace", with: "work")
        let word = remarks.utf16.count
        let url = try file("a.dsl", text), empty = try file("b.dsl", "")
        try launch([open(url), pause(500), select(word + 4), ["op": "scroll-text", "range": [word - 20, 0]], pause(300), ui("plain"), place("before"),
                    type("space"), split("a"), until(label, "Контейнеры", timeout: 40), place("after"), dump("typed"),
                    select(word, 9), type("work"), until(error, "workspace {"), eval(label, "broken"), ui("broken"),
                    select(word, 4), type("workspace"), until(error, "none"), eval(label, "again"),
                    open(empty), pause(300), ["op": "type", "text": "workspace_id", "intervalMs": 60], pause(800), ui("other"),
                    select(0, 12), type("workspace {\n}"), split("b"), state("\"mode\":\"split\"")])
        XCTAssertEqual(try toolbar("plain"), [])
        let top = { (name: String) in try XCTUnwrap(self.json(name)["top"] as? [Double], name) }
        XCTAssertEqual(try top("before")[0], try top("after")[0])
        XCTAssertEqual(try top("before")[2], try top("after")[2], accuracy: 2)
        XCTAssertEqual(try tab("typed")["selection"] as? [Int], [word + 9, 0])
        XCTAssertTrue(try value("broken").contains("Контейнеры"), "the last picture")
        XCTAssertEqual(try pressed("broken"), ["split"])
        XCTAssertTrue(try value("again").contains("Контейнеры"))
        XCTAssertEqual(try toolbar("other"), [], "a part of another word")
    }

    // "Save As" gives a tab another kind.
    func testAnotherNameOfTheFile() throws {
        let foreign = try file("a.dsl", acpi), ours = try file("b.dsl", shop)
        try launch([open(foreign), pause(500), ["op": "save-as", "path": path("c.md")], uiUntil("toolbar", has: "\"id\":\"split\""), ui("document"),
                    ["op": "save-as", "path": path("d.dsl")], uiUntil("toolbar", hasNot: "\"id\":\"split\""), ui("foreign"),
                    open(ours), until(label, "Контейнеры", timeout: 40)])
        XCTAssertTrue(try toolbar("document").contains("wysiwyg"))
        XCTAssertEqual(try toolbar("foreign"), [])
        XCTAssertEqual(try String(contentsOfFile: path("d.dsl"), encoding: .utf8), acpi)
    }

    // A large foreign file becomes a large document: no formatted text, before anything is typed too.
    func testAnotherNameOfALargeFile() throws {
        let text = acpi + String(repeating: "// words of another language\n", count: 100_000)
        try launch([open(try file("a.dsl", text)), pause(500), ["op": "save-as", "path": path("b.md")], uiUntil("toolbar", has: "\"id\":\"split\""),
                    command("mode-wysiwyg"), pause(500), md("large"), ui("large")])
        XCTAssertEqual(try json("large.md")["mode"] as? String, "source")
        XCTAssertEqual(try pressed("large"), ["source"])
    }

    // Together with `!include` (IVZH-369): the paths of a file and of an image start in the folder of the file.
    func testIncludesOfAFile() throws {
        for folder in ["doc/c4/parts", "shared"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        _ = try file("doc/c4/parts/ann.dsl", "ann = person \"Ann\"")
        _ = try file("shared/bob.dsl", "bob = person \"Bob\"")
        let body = "workspace {\nmodel {\n!include parts\n!include ../../shared\nann -> bob \"Knows\"\n}\n}\n"
        let url = try file("doc/c4/x.dsl", body), picture = try file("doc/a.md", "![](c4/x.dsl)\n\nend\n")
        let asked = "[...document.querySelectorAll('.diagram .bad')].map(d => d.innerText).join()"
        let press = eval("(document.querySelector('.diagram .bad button').click(), 1)", "x")
        // A question is not answered by a click that comes right after it.
        try launch([open(url), until(asked, "Разрешить", timeout: 40), eval(asked, "asked"), pause(1200), press, until(label, "Ландшафт систем"),
                    open(picture), command("mode-split"), until(asked, "Разрешить", timeout: 40), pause(1200), press, until(label, "Ландшафт систем"),
                    command("mode-wysiwyg"), select(16), state("\"c4/x.dsl\":\"image", timeout: 40)])
        let question = try value("asked")
        XCTAssertTrue(question.contains("/shared/") && !question.contains("parts"), question)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), body)
    }

    // IVZH-403: an image whose file includes only a folder outside. Its frame has at once the height of the whole question,
    // and the answer is enough for the picture.
    func testAnImageThatIncludesAFolderOutside() throws {
        let long = "shared-" + String(repeating: "W", count: 200), far = long + "/" + long
        for folder in ["doc/c4", far] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        _ = try file("\(far)/bob.dsl", "bob = person \"Bob\"")
        _ = try file("doc/c4/x.dsl", "workspace {\nmodel {\n!include ../../\(far)\n}\n}\n")
        let text = "top\n\n![](c4/x.dsl)\n\nend\n", url = try file("doc/a.md", text)
        try launch([["op": "window-width", "size": 700], open(url), command("mode-wysiwyg"), state("\"c4/x.dsl\":\"frame+", timeout: 40), md("first"),
                    pause(1200), md("later"), command("test-press-load", "c4/x.dsl"), state("\"c4/x.dsl\":\"image", timeout: 40),
                    ["op": "save"], pause(300)])
        let frame = { (name: String) in try XCTUnwrap((self.json(name + ".md")["images"] as? [String: String])?["c4/x.dsl"], name) }
        let first = try frame("first")
        XCTAssertTrue(first.hasPrefix("frame+ Диаграмма подключает файлы не из папки документа:\n"), first)
        XCTAssertTrue(first.contains("/\(far)/ ("), first)
        XCTAssertFalse(first.hasSuffix(" cut"), first)
        XCTAssertEqual(try frame("later"), first)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    // AC-2, AC-19 for a block, FR-20: code of another language stays code, and a diagram stays a diagram with an error in it.
    func testBlocks() throws {
        let text = "```dsl\n\(acpi)```\n\n```dsl\n\(shop)```\n\n```structurizr-dsl\nmodel {\n}\n```\n"
        let url = try file("a.md", text), word = at("workspace", in: text)
        let code = "document.querySelector('main > div:first-child pre')?.innerText ?? ''"
        try launch([open(url), command("mode-split"), until(label, "Контейнеры", timeout: 40), eval(diagrams, "count"), eval(code, "code"),
                    until(error, "Строка 1"), choose(0), until(label, "Контекст системы"),
                    select(word, 9), type("work"), until("document.querySelectorAll('.diagram .bad').length", "2"), pause(700), eval(label, "broken"),
                    command("mode-wysiwyg"), state("\"formatted\":true"), state("workspace {"), pause(700), md("formatted"),
                    select(word, 4), type("workspace"), select(0), state("\"label\":\"Контекст системы", timeout: 40),
                    command("mode-split"), until(label, "Контекст системы"),
                    // The error stays with the last picture until there is a new one.
                    until("document.querySelectorAll('.diagram .bad').length", "1"), eval("document.querySelectorAll('.diagram .bad').length", "errors"),
                    ["op": "save"], pause(300)])
        XCTAssertEqual(try value("count"), "2")
        XCTAssertTrue(try value("code").contains("DefinitionBlock"))
        XCTAssertTrue(try value("broken").contains("Контекст системы"), "the last picture")
        let formatted = try XCTUnwrap(json("formatted.md")["diagrams"] as? [[String: Any]])
        XCTAssertTrue("\(try XCTUnwrap(formatted.first)["texts"] ?? "")".contains("workspace {"), "the block with the error is the first diagram")
        XCTAssertEqual(try value("errors"), "1")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    // The same from an empty block, in the formatted text and on the page.
    func testABlockBecomesADiagram() throws {
        let url = try file("a.md", "```dsl\n\n```\n\nend\n")
        for mode in ["mode-split", "mode-wysiwyg"] {
            let drawn = mode == "mode-split" ? until(label, "Контейнеры", timeout: 40) : state("\"label\":\"Контейнеры", timeout: 40)
            try launch([open(url), command(mode), pause(500), select(7), type(String(shop.dropLast())), pause(1000), select(at("```\n\nend", in: "```dsl\n\(shop)```\n\nend\n") + 6),
                        drawn, ["op": "action", "name": "undo:"], pause(200), ["op": "save"], pause(300)])
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "```dsl\n\n```\n\nend\n", mode)
        }
    }

    // FR-4, FR-25…27: an image shows the views of its file; one of another language is a frame.
    func testImages() throws {
        _ = try file("x.dsl", shop)
        _ = try file("y.dsl", acpi)
        let text = "top\n\n![a](x.dsl)\n\n![b](y.dsl)\n", url = try file("a.md", text)
        let choices = { (name: String) in try XCTUnwrap((self.json(name + ".md")["choices"] as? [String: String])?["x.dsl"], name) }
        let shown = { (want: String) in self.state("\"x.dsl\":\"\(want)", timeout: 40) }
        try launch([open(url), command("mode-split"), until(label, "Контейнеры", timeout: 40), until(error, "Это не Structurizr DSL"),
                    choose(0, in: ".pic .diagram"), until(label, "Контекст системы"),
                    command("mode-wysiwyg"), shown("*Контекст системы"), md("carried"),
                    command("test-image-view", "1"), shown("Контекст системы: Shop (around)\\u000a*Контейнеры"), pause(500), md("chosen"),
                    command("mode-split"), until(label, "Контейнеры"),
                    command("mode-source"), pause(300), command("mode-split"), until(label, "Контейнеры"),
                    command("mode-wysiwyg"), shown("Контекст системы: Shop (around)\\u000a*Контейнеры"),
                    select(6), command("diagram-open"), large("Контейнеры"), command("test-large-view", "0"), large("Контекст системы"),
                    // On the line with the cursor there is no image.
                    select(0), shown("*Контекст системы"),
                    select(6), command("test-save-to", path("saved.svg")), command("diagram-svg"), uiUntil("toolbar", has: "Картинка сохранена"),
                    ["op": "save"], pause(300)])
        XCTAssertEqual(try choices("carried"), "*Контекст системы: Shop (around)\nКонтейнеры: Shop (inside)")
        XCTAssertEqual(try choices("chosen"), "Контекст системы: Shop (around)\n*Контейнеры: Shop (inside)")
        let images = try XCTUnwrap(json("chosen.md")["images"] as? [String: String])
        XCTAssertTrue(try XCTUnwrap(images["x.dsl"]).hasPrefix("image"), images.description)
        XCTAssertTrue(try XCTUnwrap(images["y.dsl"]).contains("Это не Structurizr DSL"), images.description)
        let svg = try String(contentsOfFile: path("saved.svg"), encoding: .utf8)
        XCTAssertTrue(svg.contains("Ann") && !svg.contains(">Web<"), svg)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    // AC-4, FR-5: two images of one file show different views, without a list; one that the file does not have names all keys.
    func testAnImageOfOneView() throws {
        _ = try file("x.dsl", shop.replacingOccurrences(of: "container shop inside", with: "filtered around include Person people\n    container shop inside"))
        let text = "top\n\n![a](x.dsl#ar%6Fund)\n\n![b](x.dsl#inside)\n\n![c](x.dsl#none)\n", url = try file("a.md", text)
        let labels = "[...document.querySelectorAll('.diagram .sheet')].map(d => d.getAttribute('aria-label')).join('|')"
        let lists = "[...document.querySelectorAll('.diagram select')].filter(s => s.offsetParent).length"
        let reason = "Нет вида с ключом none. В файле есть: around, people, inside"
        try launch([["op": "window-grow", "size": 500], open(url), command("mode-split"), until("(l => l.includes('Контекст системы') && l.includes('Контейнеры'))(\(labels))", "true", timeout: 40), until(error, "Нет вида"),
                    eval(error, "error"), eval(lists, "lists"),
                    command("mode-wysiwyg"), state("\"x.dsl#inside\":\"image", timeout: 40), state("\"x.dsl#ar%6Fund\":\"image", timeout: 40),
                    state("Нет вида с ключом none", timeout: 40), md("formatted"),
                    select(at("![b]", in: text) + 1), command("diagram-open"), large("Контейнеры"),
                    select(at("![a]", in: text) + 1), command("diagram-open"), large("Контекст системы"),
                    command("test-save-to", path("saved.svg")), command("diagram-svg"), uiUntil("toolbar", has: "Картинка сохранена")])
        let said = try value("error")
        XCTAssertTrue(said.contains(reason), said)
        XCTAssertEqual(try value("lists"), "0")
        XCTAssertEqual(try json("formatted.md")["choices"] as? [String: String] ?? [:], [:])
        let images = try XCTUnwrap(json("formatted.md")["images"] as? [String: String])
        XCTAssertTrue(try XCTUnwrap(images["x.dsl#none"]).contains(reason), images.description)
        let svg = try String(contentsOfFile: path("saved.svg"), encoding: .utf8)
        XCTAssertTrue(svg.contains("Shop") && !svg.contains(">Web<"), svg)
    }

    private func large(_ want: String) -> [String: Any] {
        ["op": "pluginUntil", "name": "\(id)/test-large", "path": path("until-\(UUID().uuidString)"), "pattern": want, "timeout": 30]
    }
}
