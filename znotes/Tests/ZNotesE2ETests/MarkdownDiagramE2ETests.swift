import AppKit
import XCTest

/// Diagrams of Mermaid (IVZH-256) and PlantUML (IVZH-257) in the preview.
final class MarkdownDiagramE2ETests: MarkdownTestCase {
    /// For every diagram: what is shown and with what words.
    private let shown = """
        [...document.querySelectorAll('.diagram')].map(d => (d.querySelector('img') ? 'image' : 'source') + (d.querySelector('.bad') ? '+error' : ''))
        """
    private let words = "document.querySelector('main').innerText"
    private func block(_ text: String, _ language: String = "mermaid") -> String { "```\(language)\n\(text)\n```\n" }

    private func programs(of pid: pid_t) -> [pid_t] { ProcessInspector.children(of: pid, named: "znotes-diagram") }

    /// Another program in the place of the one that draws; the rest of the plugin is the same.
    private func plugins(drawing script: String) throws -> [String: String] {
        let folder = root.appendingPathComponent("plugins")
        try FileManager.default.copyItem(at: dist(), to: folder)
        let program = folder.appendingPathComponent("\(id)/znotes-diagram")
        try "#!/bin/sh\n\(script)\n".write(to: program, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        return ["ZNOTES_BUILTIN_PLUGINS_DIR": folder.path]
    }

    // AC-D1, FR-D1, FR-D3, FR-D25: diagrams anywhere in a document, whatever line breaks it has; the file does not change.
    func testDiagramsInADocument() throws {
        let text = """
            # Diagrams

            ```mermaid
            sequenceDiagram
                title Вход
                Аня->>Bob: Привет
            ```

            - item

              ~~~Mermaid
              graph TD; A[one]-->B
              ~~~

            > ```mermaid
            > %%{init: {"layout": "elk"}}%%
            > graph TD; A[one]-->B
            > ```

            ```mermaid
            graph LR; X-->Y
            pie
              "a" : 1
            ```

            ```mermaid
            graph TD; A[one]-->B
            ```

            ```mermaid

            ```

            ```js
            let x
            ```

            ```mermaid
            graph TD; not closed
            """
        let all = "JSON.stringify(\(shown)) === JSON.stringify(Array(5).fill('image'))"
        let facts = """
            [...document.querySelectorAll('.diagram img')].map(i => [i.alt, i.title, i.naturalWidth > 50, i.width <= innerWidth, i.src.split('/').slice(0, 4).join('/')])
            """
        for (name, breaks) in [("lf.md", "\n"), ("crlf.md", "\r\n"), ("mixed.md", "")] {
            var body = "\u{feff}" + text.replacingOccurrences(of: "\n", with: breaks.isEmpty ? "\n" : breaks)
            if breaks.isEmpty { body = body.replacingOccurrences(of: "graph TD; A[one]-->B\n", with: "graph TD; A[one]-->B\r\n") }
            let url = try file(name, body), before = try Data(contentsOf: url)
            try launch([open(url), command("mode-split"), until(all, "true", timeout: 20), eval(facts, "facts"), eval(words, "words"),
                        eval("[...document.querySelectorAll('.diagram figcaption')].map(c => c.innerText)", "notes"),
                        eval("[...document.querySelectorAll('pre')].map(p => p.innerText)", "code"),
                        eval("document.querySelectorAll('.diagram')[1].closest('li') !== null && document.querySelectorAll('.diagram')[2].closest('blockquote') !== null", "inside"),
                        eval("new Set([...document.querySelectorAll('.diagram img')].map(i => i.src)).size", "different")])
            let facts = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value("facts").utf8)) as? [[Any]])
            XCTAssertEqual(facts.map { $0[0] as? String }, ["Диаграмма последовательности: Вход", "Блок-схема", "Блок-схема", "Блок-схема", "Блок-схема"], name)
            for fact in facts {
                XCTAssertEqual(fact[1] as? String, "Mermaid 13.0.0")
                XCTAssertEqual(fact[2] as? Bool, true)
                XCTAssertEqual(fact[3] as? Bool, true)
                XCTAssertEqual(fact[4] as? String, "znotes-md://page/diagram")
            }
            XCTAssertEqual(try value("notes"), "[\"Раскладки ELK нет, взята обычная\",\"Показано 1 из 2\"]", name)
            XCTAssertEqual(try value("inside"), "true")
            XCTAssertEqual(try value("different"), "4", "the same diagram is drawn once")
            let code = try value("code")
            XCTAssertTrue(code.contains("graph TD; not closed") && code.contains("let x") && !code.contains("sequenceDiagram"), code)
            XCTAssertFalse(try value("words").contains("diagram"), "an empty block is not an error")
            XCTAssertEqual(try Data(contentsOf: url), before)
        }
    }

    // FR-D10, FR-D11, FR-D22: while the text is wrong the last good picture stays, with the reason in words that can be copied.
    func testATextWithAnError() throws {
        let text = "top\n\n" + block("sequenceDiagram\n  A->>B: one") + "\n" + block("sequenceDiagram\n  A->>B: <b>bold</b>\n  <i>wrong</i> line")
        let at = (text as NSString).range(of: "one").location + 3
        let first = "document.querySelectorAll('.diagram')[0]", second = "document.querySelectorAll('.diagram')[1]"
        try launch([open(try file("a.md", text)), command("mode-split"), until(shown, #"["image","source+error"]"#, timeout: 20),
                    eval("\(second).innerText", "second"), eval("\(second).querySelectorAll('b, i').length", "tags"),
                    eval("globalThis.image = \(first).querySelector('img'), 1", "x"),
                    ["op": "select", "range": [at, 0]], ["op": "type", "text": "\nwrong "],
                    until(shown, #"["image+error","source+error"]"#),
                    eval("\(first).innerText", "wrong"), eval("\(first).querySelector('img') === image", "same"),
                    eval("(getSelection().selectAllChildren(\(first).querySelector('.bad')), getSelection().toString())", "copied"),
                    ["op": "action", "name": "undo:"], until(shown, #"["image","source+error"]"#),
                    // Without its last line the block goes on to the end of the next one.
                    ["op": "select", "range": [(text as NSString).range(of: "```\n\n").location, 3]], ["op": "type", "text": "~"],
                    until("document.querySelectorAll('.diagram').length", "1")])
        let reason = try value("second")
        XCTAssertTrue(reason.contains("Строка 3 диаграммы: Expected"), reason)
        XCTAssertTrue(reason.contains("Mermaid 13.0.0") && reason.contains("<i>wrong</i> line"), reason)
        XCTAssertEqual(try value("tags"), "0")
        let wrong = try value("wrong")
        XCTAssertTrue(wrong.contains("Показан последний верный вариант диаграммы"), wrong)
        XCTAssertFalse(wrong.contains("sequenceDiagram"), "the picture is instead of the text")
        XCTAssertEqual(try value("same"), "true")
        XCTAssertTrue(try value("copied").contains("Строка 3 диаграммы"))
    }

    // AC-D5, FR-D10: a pause of the user brings a new picture in a second, and typing without pauses one every two.
    func testPicturesFollowTheText() throws {
        let text = block("graph TD; A[x]-->B")
        let watch = """
            (globalThis.times = [performance.now()], new MutationObserver((all) => {
              if (all.some(m => [...m.addedNodes].some(n => n.querySelector?.('img')))) times.push(performance.now());
            }).observe(document.querySelector('main'), { childList: true, subtree: true }), 1)
            """
        try launch([open(try file("a.md", text)), command("mode-split"), until(shown, "image", timeout: 20), eval(watch, "x"),
                    ["op": "select", "range": [(text as NSString).range(of: "x").location, 0]],
                    ["op": "type", "text": String(repeating: "word ", count: 50), "intervalMs": 20],
                    eval("Math.max(...times.slice(1).map((t, i) => t - times[i]))", "gap"),
                    eval("globalThis.typed = performance.now(), 1", "x"), pause(1000),
                    eval("document.querySelector('.diagram img').naturalWidth", "width"), eval("times.at(-1) - typed", "pause")])
        XCTAssertLessThan(try XCTUnwrap(Double(try value("gap"))), 2000)
        XCTAssertLessThan(try XCTUnwrap(Double(try value("pause"))), 1000)
        XCTAssertGreaterThan(try XCTUnwrap(Double(try value("width"))), 150)
    }

    // FR-D18: colors of the app, and those of the author on a sheet of their own.
    func testThemes() throws {
        let text = block("graph TD; A-->B") + "\n" + block("%%{init: {\"theme\": \"forest\"}}%%\ngraph TD; A-->B") + "\n"
            + block("%%{init: {\"theme\": \"dark\"}}%%\ngraph TD; A-->B")
        let sheets = "[...document.querySelectorAll('.diagram .sheet')].map(s => getComputedStyle(s).backgroundColor)"
        let sources = "[...document.querySelectorAll('.diagram img')].map(i => i.src).join()"
        let dark = "matchMedia('(prefers-color-scheme: dark)').matches"
        try launch([open(try file("a.md", text)), command("mode-split"), ["op": "theme", "index": 1], until(dark, "false"),
                    until("\(shown).join()", "image,image,image", timeout: 20), pause(500), eval(sheets, "light"),
                    eval("globalThis.before = \(sources), 1", "x"),
                    ["op": "theme", "index": 2], until("\(dark) && \(sources) !== before", "true"), pause(500), eval(sheets, "dark"),
                    ["op": "theme", "index": 1], until("!\(dark) && \(sources) === before", "true")])
        let want = #"["rgba(0, 0, 0, 0)","rgb(255, 255, 255)","rgb(30, 30, 30)"]"#
        XCTAssertEqual(try value("light"), want)
        XCTAssertEqual(try value("dark"), want)
    }

    // IVZH-282: a diagram inside a definition and next to one.
    func testDiagramsInDefinitions() throws {
        let inside = "term\n: words\n\n  ```mermaid\n  graph TD; A-->B\n  ```\n\n"
        try launch([open(try file("a.md", inside + "# next\n\n" + block("graph TD; C-->D") + "\nother\n: last\n")), command("mode-split"),
                    until("JSON.stringify(\(shown))", "[\\\"image\\\",\\\"image\\\"]", timeout: 20),
                    eval("document.querySelectorAll('dd .diagram').length + ' ' + document.querySelectorAll('dd').length", "where")])
        XCTAssertEqual(try value("where"), "\"1 2\"")
    }

    // FR-D12, FR-D17: a diagram is one block for scrolling together, and its appearing does not move the reader.
    func testScrollingWithDiagrams() throws {
        let wide = "graph LR; " + (0..<30).map { "n\($0)[node number \($0)]-->n\($0 + 1)" }.joined(separator: "; ")
        let part = { (n: Int) in "## Section \(n)\n\n" + self.block(n % 2 == 0 ? wide + "; z\(n)" : "graph TD; A\(n)-->B-->C-->D") + "\nsome words\n\n" }
        let text = (0..<30).map(part).joined()
        let top = "(() => { const h = [...document.querySelectorAll('h2')].find(h => h.getBoundingClientRect().bottom > 0); return h.textContent + ' ' + Math.round(h.getBoundingClientRect().top) })()"
        func section(_ n: Int) -> [String: Any] { ["op": "scroll-text", "range": [(text as NSString).range(of: "## Section \(n)\n").location, 0]] }
        try launch([open(try file("a.md", text)), command("mode-split"), until("document.querySelectorAll('h2').length", "30", timeout: 20),
                    until("document.querySelectorAll('.diagram img').length > 0", "true"),
                    eval("document.querySelectorAll('.diagram img').length < 30", "lazy"),
                    section(15), until(top, "Section 15 "), pause(1000), eval(top, "top-0"),
                    section(25), until(top, "Section 25 "), pause(1000), eval(top, "top-1"),
                    section(15), until(top, "Section 15 "), pause(300), eval(top, "top-2"),
                    eval("[...document.querySelectorAll('.diagram img')].every(i => i.getBoundingClientRect().right <= innerWidth)", "fits"),
                    // The page leads: the middle of a diagram is the middle of its lines.
                    eval("(scrollTo(0, 0), 1)", "x"), state("\"first\":\"## Section 0\"")])
        XCTAssertEqual(try value("lazy"), "true")
        XCTAssertEqual(try value("fits"), "true")
        XCTAssertEqual(try value("top-0"), try value("top-2"))
        for name in ["top-0", "top-1"] {
            let y = try XCTUnwrap(Int(value(name).trimmingCharacters(in: ["\""]).split(separator: " ").last ?? ""))
            XCTAssertLessThan(abs(y), 60, name)
        }
    }

    // NFR-D6: without diagrams nothing is started, and turning the plugin off ends the program.
    func testTheProgramRunsOnlyWhenItIsNeeded() throws {
        var seen: [Int] = []
        try launch([open(try file("a.md", "# plain\n\n```js\nx\n```\n")), command("mode-split"), until("document.body.innerText", "plain"), pause(700)],
                   during: { seen.append(self.programs(of: $0).count) })
        XCTAssertEqual(seen.max(), 0)
        seen = []
        try launch([open(try file("b.md", block("graph TD; A-->B"))), command("mode-split"), until(shown, "image", timeout: 20), pause(500),
                    ["op": "disablePlugin", "name": id], pause(1500), ui("off")], during: {
                        let here = FileManager.default.fileExists(atPath: self.path("off.ui"))
                        if !here || seen.last != 0 { seen.append(self.programs(of: $0).count) }
                    })
        XCTAssertEqual(seen.max(), 1)
        XCTAssertEqual(seen.last, 0)
    }

    // NFR-D1, NFR-D3: nothing goes to the network, whatever the author has written.
    func testHostileDiagrams() throws {
        let server = try CountingServer()
        let web = "http://127.0.0.1:\(server.port)"
        let text = [
            "flowchart TD\n  A@{ img: \"\(web)/image.png\", label: \"L\", h: 60, w: 60 }\n  A-->B\n  click B \"\(web)/click\"",
            "%%{init: {\"themeCSS\": \"* { background: url(\(web)/css) } @import '\(web)/import'\", \"securityLevel\": \"loose\"}}%%\ngraph TD; A-->B",
            "%%{init: {\"fontFamily\": \"x</style><img src=\(web)/font>\"}}%%\ngraph TD; A-->B",
            "%%{init: {\"flowchart\": {\"htmlLabels\": true}}}%%\ngraph TD; A[\"<img src=\(web)/label onerror=alert(1)>\"]-->B",
            "sequenceDiagram\n  accTitle: <img src=\(web)/title>\n  participant A\n  link A: Site @ \(web)/link\n  A->>A: x",
            "graph TD; A-->B\nstyle A fill:url(\(web)/fill)",
        ].map { block($0) }.joined(separator: "\n")
        try launch([open(try file("a.md", text)), command("mode-split"), until("\(shown).filter(s => s.startsWith('image')).length >= 5", "true", timeout: 20),
                    pause(1000), eval("document.querySelectorAll('.diagram script, .diagram a, .diagram style, .diagram svg').length", "bad"),
                    eval("[...document.querySelectorAll('.diagram img')].map(i => i.alt).join('|')", "labels")])
        XCTAssertEqual(server.stop(), 0, "\(server.paths)")
        XCTAssertEqual(try value("bad"), "0")
        XCTAssertTrue(try value("labels").contains("<img src="), "HTML in a title is a text")
    }

    // AC-D1, AC-D2, AC-D3, FR-D3, FR-D5, FR-D25: PlantUML and C4 from inside of znotes, without `@startuml` too.
    func testPlantUMLInADocument() throws {
        let home = "https://raw.githubusercontent.com/plantuml-stdlib/C4-PlantUML"
        let person = "\nPerson(u, \"User\")\nContainer(w, \"Web\", \"Rust\")\nRel(u, w, \"Uses\")"
        let text = [
            block("@startuml\ntitle Вход\nАня -> Bob : Привет\n@enduml", "plantuml"),
            block("Bob -> Alice : hello", "PUML"),
            block("@startuml\nclass A\n@enduml\n@startuml\nclass B\n@enduml", "puml"),
            block("!include <C4/C4_Container>" + person, "plantuml"),
            block("!define V v2.9.0\n!include \(home)/V/C4_Container.puml" + person, "plantuml"),
            block("graph TD; A-->B"),
        ].joined(separator: "\n")
        for (name, body) in [("lf.md", text), ("crlf.md", "\u{feff}" + text.replacingOccurrences(of: "\n", with: "\r\n"))] {
            let url = try file(name, body), before = try Data(contentsOf: url)
            try launch([open(url), command("mode-split"), eval("(scrollTo(0, 0), 1)", "x"),
                        // Only those near the screen are drawn.
                        until("(\(shown).join() === Array(6).fill('image').join()) || (scrollTo(0, scrollY > 99 ? 0 : 1e5), false)", "true", timeout: 40),
                        eval("[...document.querySelectorAll('.diagram img')].map(i => i.alt)", "labels"),
                        eval("[...document.querySelectorAll('.diagram img')].map(i => i.title)", "engines"),
                        eval("(i => i.getAttribute('height') > 2 * i.getAttribute('width'))(document.querySelectorAll('.diagram img')[2])", "both"),
                        eval("[...document.querySelectorAll('.diagram')].map(d => d.querySelector('.sheet').className)", "sheets"),
                        eval("[...document.querySelectorAll('.diagram figcaption')].map(c => c.innerText)", "notes"),
                        ["op": "save"], pause(300)])
            XCTAssertEqual(try value("labels"), #"["Диаграмма последовательности: Вход","Диаграмма последовательности","Диаграмма классов","Диаграмма C4","Диаграмма C4","Блок-схема"]"#)
            XCTAssertEqual(try value("engines"), "[" + (Array(repeating: "\"PlantUML 1.2026.10\"", count: 5) + ["\"Mermaid 13.0.0\""]).joined(separator: ",") + "]")
            XCTAssertEqual(try value("sheets"), #"["sheet","sheet","sheet","sheet light","sheet light","sheet"]"#)
            XCTAssertEqual(try value("notes"), "[]")
            XCTAssertEqual(try value("both"), "true", "all diagrams of a block, one under another")
            XCTAssertEqual(try Data(contentsOf: url), before)
        }
    }

    // FR-D2, AC-D3: other names of the blocks and the marks of Azure DevOps. Without an end it is a text, and the file stays as it is.
    func testOtherNamesOfBlocks() throws {
        let text = "::: mermaid\ngraph TD; A-->B\n\n\nB-->C\n:::\n\n" + block("Bob -> Alice : hello", "uml") + "\n"
            + block("!include <C4/C4_Context>\nPerson(u, \"User\")", "c4plantuml") + "\n> - ::: mermaid\n>   graph TD; D-->E\n>   :::\n\n::: mermaid\ngraph TD; X-->Y\n"
        for (name, body) in [("lf.md", text), ("crlf.md", "\u{feff}" + text.replacingOccurrences(of: "\n", with: "\r\n"))] {
            let url = try file(name, body), before = try Data(contentsOf: url)
            try launch([open(url), command("mode-split"),
                        until("(\(shown).join() === Array(4).fill('image').join()) || (scrollTo(0, scrollY > 99 ? 0 : 1e5), false)", "true", timeout: 40),
                        eval("[...document.querySelectorAll('.diagram img')].map(i => i.alt)", "labels"), eval("document.body.innerText", "text"),
                        ["op": "save"], pause(300)])
            XCTAssertEqual(try value("labels"), #"["Блок-схема","Диаграмма последовательности","Диаграмма C4","Блок-схема"]"#, name)
            let words = try value("text")
            XCTAssertTrue(words.contains("::: mermaid graph TD; X-->Y"), words)
            XCTAssertEqual(try Data(contentsOf: url), before, name)
        }
    }

    // AC-D5, AC-D6, FR-D11, FR-D22: an error of PlantUML is a text of znotes, never a picture of the engine.
    func testPlantUMLWithErrors() throws {
        let text = block("Bob -> Alice : one", "plantuml") + "\n" + block("@startuml\nBob -> Alice\nfoo <b>bar</b>\n@enduml", "plantuml") + "\n"
            + block("@startfoo\nx\n@endfoo", "plantuml") + "\n" + block("Alice -> Bob : two", "plantuml")
        let at = (text as NSString).range(of: "one").location + 3
        func diagram(_ n: Int) -> String { "document.querySelectorAll('.diagram')[\(n)]" }
        try launch([open(try file("a.md", text)), command("mode-split"), until(shown, #"["image","source+error","source+error","image"]"#, timeout: 20),
                    eval("\(diagram(1)).innerText", "text"), eval("\(diagram(2)).innerText", "kind"),
                    ["op": "select", "range": [at, 0]], ["op": "type", "text": "\nwrong words "],
                    until(shown, #"["image+error","source+error","source+error","image"]"#), eval("\(diagram(0)).innerText", "wrong"),
                    ["op": "action", "name": "undo:"], until(shown, #"["image","source+error","source+error","image"]"#)])
        let reason = try value("text")
        XCTAssertTrue(reason.contains("Строка 3 диаграммы: Syntax Error?") && reason.contains("PlantUML 1.2026.10") && reason.contains("foo <b>bar</b>"), reason)
        let kind = try value("kind")
        XCTAssertTrue(kind.contains("Нет такого вида диаграмм"), kind)
        let wrong = try value("wrong")
        XCTAssertTrue(wrong.contains("Показан последний верный вариант диаграммы") && wrong.contains("Строка 2 диаграммы"), wrong)
    }

    // AC-D2, AC-D11, FR-D5, NFR-D5: nothing is asked of the network, and what is not in znotes is named.
    func testPlantUMLGoesNowhere() throws {
        let server = try CountingServer()
        let web = "http://127.0.0.1:\(server.port)"
        let missing = [
            "!include \(web)/a.puml\nA -> B", "!includeurl \(web)/b.puml\nA -> B", "!include_many \(web)/c.puml\nA -> B", "!includesub \(web)/d.puml!X\nA -> B",
            "!theme x from \(web)/themes\nA -> B", "!include ../../secret.txt\nA -> B",
            "!include https://raw.githubusercontent.com.evil.example/plantuml-stdlib/C4-PlantUML/master/C4_Container.puml\nA -> B",
        ]
        let drawn = [
            "A -> B : <img:\(web)/e.png>", "A -> B : [[javascript:alert(1) go]] [[\(web)/link there]]",
            "sprite x <svg viewBox=\"0 0 9 9\"><image href=\"\(web)/f.png\"/></svg>\nA -> B : <$x>", "!$x = %getenv(\"HOME\")\nA -> B : [$x]",
        ]
        let text = (missing + drawn).map { block($0, "plantuml") }.joined(separator: "\n") + "\n<zn-diagram lang=\"plantuml\">A -> B : raw</zn-diagram>\n"
        let done = "document.querySelector('.diagram') !== null && [...document.querySelectorAll('.diagram')].every(d => d.querySelector('img, .bad')) || (scrollTo(0, (globalThis.y = ((globalThis.y ?? 0) + 400) % document.body.scrollHeight)), false)"
        try launch([open(try file("a.md", text)), command("mode-split"), until(done, "true", timeout: 40), pause(500),
                    eval("[...document.querySelectorAll('.diagram .bad')].map(d => d.innerText).join('\\n')", "bad"),
                    eval("[document.querySelectorAll('.diagram').length, document.querySelectorAll('zn-diagram').length]", "count"),
                    eval("document.querySelectorAll('.diagram script, .diagram a, .diagram svg').length", "elements")])
        XCTAssertEqual(server.stop(), 0, "\(server.paths)")
        let bad = try value("bad")
        for address in ["\(web)/a.puml", "\(web)/b.puml", "\(web)/c.puml", "\(web)/d.puml", "\(web)/themes/puml-theme-x.puml"] {
            XCTAssertTrue(bad.contains("znotes загружает только адреса https с именем сервера: \(address)"), "\(address): \(bad)")
        }
        XCTAssertTrue(bad.contains("Файл не найден: ../../secret.txt"), bad)
        XCTAssertTrue(bad.contains("Диаграмма подключает файлы из интернета:") && bad.contains("https://raw.githubusercontent.com.evil.example/"), bad)
        XCTAssertEqual(try value("count"), "[\(missing.count + drawn.count),0]", "a diagram is a block of code, not an element of the author")
        XCTAssertEqual(try value("elements"), "0")
    }

    /// Text of the page with everything that waits for the user, and the names on its buttons.
    private let asked = "[...document.querySelectorAll('.diagram .bad')].map(d => [...d.querySelectorAll('code')].map(c => c.innerText).join(' ') + ' | ' + [...d.querySelectorAll('button')].map(b => b.innerText + (b.disabled ? ' off' : '')).join(' ')).join('; ')"
    private func press(_ n: Int, _ name: String) -> [String: Any] { eval("(document.querySelectorAll('.diagram .bad button')[\(n)].click(), 1)", name) }
    private func web(_ address: String, _ kind: String, _ text: String = "") -> [String: Any] { command("test-web", "\(address)\n\(kind)\n\(text)") }
    private func requests(_ name: String) throws -> [String] { try XCTUnwrap(json(name + ".md")["requests"] as? [String]) }

    // AC-D7, FR-D23, FR-D25: files of the folder at once, others after a question that is about this file and this tab.
    func testFilesThatADiagramIncludes() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc/sub"), withIntermediateDirectories: true)
        let outside = try file("out\u{202e}side.puml", "class Outside")
        _ = try file("doc/a.puml", "!include sub/b.puml\nclass Near")
        _ = try file("doc/sub/b.puml", "class Deep")
        try FileManager.default.createSymbolicLink(atPath: path("doc/link.puml"), withDestinationPath: outside.path)
        let text = block("!include a.puml", "plantuml") + "\n" + block("!include link.puml", "plantuml") + "\n" + block("!include none.puml", "plantuml")
        let url = try file("doc/a.md", text), other = try file("doc/b.md", block("!include ../out\u{202e}side.puml", "plantuml"))
        try launch([open(url), command("mode-split"), until(shown, #"["image","source+error","source+error"]"#, timeout: 40),
                    eval(asked, "asked"), eval(words, "words"), press(0, "x"),
                    until(shown, #"["image","image","source+error"]"#),
                    // Another file in its place: the permission is not for that one.
                    ["op": "write-file", "path": path("new.puml"), "text": "class New"], ["op": "delete-file", "path": path("doc/link.puml")],
                    ["op": "write-file", "path": path("doc/none.puml"), "text": "class Found"], command("refresh"),
                    until(shown, #"["image","image+error","image"]"#), eval(words, "gone"),
                    // Another tab has to be asked.
                    open(other), command("mode-split"), until(shown, #"["source+error"]"#), eval(asked, "other"),
                    open(url), until(shown, #"["image","image+error","image"]"#), ["op": "save"], pause(300)])
        let real = root.resolvingSymlinksInPath().path
        XCTAssertEqual(try value("asked").replacingOccurrences(of: "/private", with: ""),
                       "\"\(real)/out\\\\u{202e}side.puml | Разрешить;  | \"".replacingOccurrences(of: "/private", with: ""))
        XCTAssertTrue(try value("words").contains("Файл не найден: none.puml"))
        XCTAssertTrue(try value("gone").contains("Файл не найден: link.puml"))
        XCTAssertTrue(try value("other").contains("Разрешить"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    // FR-D23: without a file there is no folder, and "Save As" gives one.
    func testIncludesInAnUnsavedTab() throws {
        _ = try file("a.puml", "class A")
        try launch([["op": "new"], ["op": "attachPlugin", "name": id], ["op": "type", "text": block("!include a.puml", "plantuml")], command("mode-split"),
                    until(shown, #"["source+error"]"#, timeout: 40), eval(words, "unsaved"),
                    ["op": "save-as", "path": path("a.md")], until(shown, #"["image"]"#)])
        XCTAssertTrue(try value("unsaved").contains("Сохраните файл, чтобы диаграмма могла подключать другие файлы"))
    }

    // AC-D8, AC-D11, FR-D24: nothing is asked for before "Load"; what comes may name more, and that is a new question.
    func testAddressesThatADiagramIncludes() throws {
        _ = try file("key.puml", "!$key = \"secret\"")
        let home = "https://example.com/x"
        let text = [
            block("!include \(home)/a.puml?raw=true\nclass Own", "plantuml"),
            block("!include key.puml\n!include \(home)/$key", "plantuml"),
            block("!include \(home)/broken.puml", "plantuml"),
        ].joined(separator: "\n") + "\n![x](\(home)/image.png)\n"
        try launch([open(try file("a.md", text)), web("\(home)/a.puml?raw=true", "text", "!include b.puml\nclass First"),
                    web("\(home)/b.puml", "moved", "https://example.org/b.puml"), web("https://example.org/b.puml", "text", "class Second"),
                    command("mode-split"), until(shown, #"["source+error","source+error","source+error"]"#, timeout: 40),
                    eval(asked, "first"), eval(words, "words"), pause(500), md("before"),
                    press(0, "x"), until(asked, "\(home)/b.puml | Загрузить"), pause(1200), md("one"),
                    press(0, "x"), until(asked, "https://example.org/b.puml | Загрузить"), pause(1200), md("two"),
                    press(0, "x"), until(shown, #"["image","source+error","source+error"]"#), md("three"),
                    // It is not there: the user may ask once more.
                    press(0, "x"), until(words, "Не удалось загрузить \(home)/broken.puml"),
                    web("\(home)/broken.puml", "text", "class Mended"), command("refresh"), until(asked, "\(home)/broken.puml | Загрузить"),
                    press(0, "x"), until(shown, #"["image","source+error","image"]"#), md("last"),
                    eval("document.querySelectorAll('.pic button').length", "images")])
        XCTAssertEqual(try value("first"), "\"\(home)/a.puml?raw=true | Загрузить;  | ; \(home)/broken.puml | Загрузить\"")
        XCTAssertTrue(try value("words").contains("Адрес собран из подключённого файла, znotes его не загружает: \(home)/secret"))
        let all = ["\(home)/a.puml?raw=true", "\(home)/b.puml", "https://example.org/b.puml", "\(home)/broken.puml", "\(home)/broken.puml"]
        XCTAssertEqual(try requests("before"), [])
        XCTAssertEqual(try requests("one"), Array(all.prefix(1)))
        XCTAssertEqual(try requests("two"), Array(all.prefix(2)))
        XCTAssertEqual(try requests("three"), Array(all.prefix(3)))
        XCTAssertEqual(try requests("last"), all, "each once")
        XCTAssertEqual(try value("images"), "1", "images are another permission")
    }

    // IVZH-417: the same question is asked again, and the page does not show it yet. A click on the button that is there counts.
    func testAClickBeforeTheSameQuestionIsShownAgain() throws {
        let address = "https://example.com/a.puml"
        let hold = "(() => { globalThis.drawn = zn.drawn; globalThis.held = []; zn.drawn = (...a) => held.push(a); return 1; })()"
        let click = "(() => { document.querySelector('.diagram .bad button').click(); zn.drawn = drawn; held.forEach((a) => drawn(...a)); return 1; })()"
        try launch([open(try file("a.md", block("!include \(address)", "plantuml"))), web(address, "text", "class A"),
                    command("mode-split"), until(asked, "\(address) | Загрузить", timeout: 40),
                    eval(hold, "x"), command("refresh"), until("held.length > 0", "true"), md("asked"),
                    eval(click, "x"), until(shown, #"["image"]"#), md("drawn")])
        XCTAssertEqual(try requests("asked"), [])
        XCTAssertEqual(try requests("drawn"), [address])
    }

    // IVZH-347: the second click of a double click does not answer the question that has just come. One after a pause does.
    func testTheSecondClick() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc"), withIntermediateDirectories: true)
        let first = "https://example.com/t.puml", second = "https://example.org/moved.puml"
        _ = try file("common.puml", "class Common")
        let text = block("!include ../common.puml\n!include \(first)", "plantuml")
        // The second click comes as soon as the next question is there.
        let double = """
            (() => { const button = () => document.querySelector('.diagram .bad button'), was = button(); globalThis.second = 0;
              new MutationObserver((_, o) => { const b = button(); if (b && b !== was) { o.disconnect(); b.click(); second = 1; } })
                .observe(document.body, { subtree: true, childList: true });
              was.click(); return 1; })()
            """
        try launch([open(try file("doc/a.md", text)), web(first, "moved", second), web(second, "text", "class Far"),
                    command("mode-split"), until(asked, "Разрешить", timeout: 40),
                    eval(double, "x"), until("second", "1"), pause(1500), eval(asked, "files"), md("files"),
                    eval(double, "x"), until("second", "1"), pause(1500), eval(asked, "web"), md("web"),
                    press(0, "x"), until(shown, #"["image"]"#), md("drawn")])
        XCTAssertEqual(try requests("files"), [])
        XCTAssertEqual(try value("files"), "\"\(first) | Загрузить\"")
        XCTAssertEqual(try requests("web"), [first])
        XCTAssertEqual(try value("web"), "\"\(second) | Загрузить\"")
        XCTAssertEqual(try requests("drawn"), [first, second])
    }

    // FR-D24: the permission for images opens nothing else, and another tab or the same one opened again has to ask.
    func testPermissionsAreApart() throws {
        let server = try CountingServer(answer: try png("", 4, 4))
        let address = "https://example.com/a.puml"
        let text = "![x](http://127.0.0.1:\(server.port)/a.png)\n\n" + block("!include \(address)", "plantuml")
        let a = try file("a.md", text), b = try file("b.md", text)
        try launch([open(a), web(address, "text", "class A"), command("mode-split"), until(asked, "\(address) | Загрузить", timeout: 40),
                    command("load-images"), until("document.querySelector('.pic img') !== null", "true"),
                    until(asked, "\(address) | Загрузить"), md("images"),
                    press(0, "x"), until(shown, #"["image"]"#),
                    open(b), command("mode-split"), until(asked, "\(address) | Загрузить"), md("other"),
                    open(a), until(shown, #"["image"]"#), ["op": "action", "name": "closeTab:"],
                    open(a), command("mode-split"), until(asked, "\(address) | Загрузить"), md("again")])
        _ = server.stop()
        XCTAssertEqual(try requests("images"), [])
        XCTAssertEqual(try requests("other"), [address])
        XCTAssertEqual(try requests("again"), [address])
    }

    // AC-D12, FR-D18: themes of the author on a sheet, light or dark as the theme is.
    func testPlantUMLThemes() throws {
        let text = ["A -> B : x", "!theme cyborg\nA -> B : x", "!theme materia\nA -> B : x"].map { block($0, "puml") }.joined(separator: "\n")
        let sheets = "[...document.querySelectorAll('.diagram .sheet')].map(s => getComputedStyle(s).backgroundColor)"
        let sources = "[...document.querySelectorAll('.diagram img')].map(i => i.src)"
        let dark = "matchMedia('(prefers-color-scheme: dark)').matches"
        try launch([open(try file("a.md", text)), command("mode-split"), ["op": "theme", "index": 1], until(dark, "false"),
                    until("\(shown).join()", "image,image,image", timeout: 20), pause(500), eval(sheets, "light"),
                    eval("globalThis.before = \(sources), 1", "x"),
                    ["op": "theme", "index": 2], until("\(dark) && \(sources)[0] !== before[0]", "true"), pause(500), eval(sheets, "dark")])
        let want = #"["rgba(0, 0, 0, 0)","rgb(30, 30, 30)","rgb(255, 255, 255)"]"#
        XCTAssertEqual(try value("light"), want)
        XCTAssertEqual(try value("dark"), want)
    }

    // AC-D10, FR-D20: every template is drawn, with the labels of every language of znotes. Undo removes them one by one.
    func testTemplates() throws {
        let names = ["sequence", "c4-context", "c4-container", "class", "state", "er"]
        let commands = names.map { "diagram-plantuml-" + $0 } + ["diagram-plantuml-activity", "diagram-mermaid-flowchart"] + names.map { "diagram-mermaid-" + $0 }
            + ["diagram-structurizr-c4-context", "diagram-structurizr-c4-container"]
        let folder = root.appendingPathComponent("plugins")
        try FileManager.default.copyItem(at: dist(), to: folder)
        for name in ["lang-es", "lang-pt-br", "lang-pt-pt"] {
            try FileManager.default.copyItem(at: packageRoot.appendingPathComponent("plugins/\(name)"), to: folder.appendingPathComponent(name))
        }
        for (language, customer) in [("ru", "Покупатель"), ("en", "Customer"), ("es", "Cliente"), ("pt-BR", "Cliente"), ("pt-PT", "Cliente")] {
            let url = try file("\(language).md", "")
            var steps = [open(url), command("mode-split")] + commands.map { command($0) }
            steps += [until("document.querySelectorAll('.diagram').length", "\(commands.count)", timeout: 20)]
            // Pictures are drawn when they are close to the screen.
            for n in commands.indices {
                steps += [eval("document.querySelectorAll('.diagram')[\(n)].scrollIntoView(), 1", "x"),
                          until("document.querySelectorAll('.diagram')[\(n)].querySelector('img')?.naturalWidth > 50", "true", timeout: 20)]
            }
            steps += [eval("document.querySelectorAll('.bad, .diagram figcaption').length", "troubles"), ui("all")]
            steps += commands.map { _ in ["op": "action", "name": "undo:"] } + [ui("none")]
            try launch(steps, env: ["ZNOTES_LANG": language, "ZNOTES_BUILTIN_PLUGINS_DIR": folder.path])
            XCTAssertEqual(try value("troubles"), "0", language)
            XCTAssertTrue(try XCTUnwrap(json("all.ui")["text"] as? String).contains("\"\(customer)\""), language)
            XCTAssertEqual(try json("none.ui")["text"] as? String, "", language)
            for name in ["all", "none"] { try FileManager.default.removeItem(atPath: path(name + ".ui")) }
        }
    }

    // NFR-D2, NFR-D4: a program that breaks, lies or hangs leaves znotes as it was.
    func testAProgramThatIsNotTheRealOne() throws {
        let text = block("graph TD; A-->B") + "\nafter\n"
        for (name, script, want) in [
            ("ends", "exit 1", "не дала верного ответа"),
            ("noise", "head -c 1 >/dev/null; printf 'ZNS2xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'; sleep 1", "не дала верного ответа"),
            ("html", "head -c 1 >/dev/null; printf 'ZNE4\\000\\007\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\016\\000\\000\\000<b>wrong</b>!!\\000\\000\\000\\000\\000\\000\\000\\000'; sleep 5", "Строка 7 диаграммы: <b>wrong</b>!!"),
        ] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("plugins"))
            try launch([open(try file("\(name).md", text)), command("mode-split"), until(words, want, timeout: 20),
                        eval("document.querySelectorAll('.diagram b').length", "tags"), eval(words, "words"),
                        ["op": "type", "text": "still "], until(words, "still")], env: plugins(drawing: script))
            XCTAssertEqual(try value("tags"), "0")
            XCTAssertTrue(try value("words").contains("graph TD; A-->B"), "the text is there")
        }
    }

    func testAProgramThatHangs() throws {
        let text = block("graph TD; A-->B") + "\nafter\n"
        var most = 0
        try launch([open(try file("a.md", text)), command("mode-split"), until("document.querySelectorAll('.diagram pre').length", "1", timeout: 20),
                    ["op": "select", "range": [(text as NSString).length, 0]], ["op": "type", "text": "typed "], until(words, "typed"),
                    until(words, "дольше 10 секунд", timeout: 20), ["op": "mark", "path": path("stopped")], pause(500)],
                   env: plugins(drawing: "while :; do sleep 0.2; done"), during: { most = max(most, ProcessInspector.children(of: $0, named: "sh").count) })
        XCTAssertLessThanOrEqual(most, 1, "it is not started again for the same text")
    }
}
