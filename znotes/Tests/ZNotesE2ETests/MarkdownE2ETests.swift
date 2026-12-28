import AppKit
import XCTest

/// End-to-end tests of the built-in Markdown plugin: the real app and the real web view.
/// Needs plugins/markdown/build.sh. The names in comments are criteria of the requirements (AC-…) and of the plan (numbers).
final class MarkdownE2ETests: MarkdownTestCase {
    // MARK: Attaching and modes

    // AC-C1, AC-C3, 10: which tabs get the buttons, the mode a file opens in, both also after a restart.
    func testButtonsAndTheModeOfNewFiles() throws {
        let files = try ["README.MD", "a.txt", "b.md", "c.markdown"].map { try file($0, "# x") }
        try launch([open(files[0]), ui("first"), md("first"),
                    ["op": "toolbarClick", "name": "split"], ui("clicked"),
                    ["op": "toolbarClick", "name": "split"], ui("again"),
                    open(files[1]), ui("txt"), ["op": "attachPlugin", "name": id], ui("txt-on"),
                    open(files[2]), md("second")])
        XCTAssertEqual(try toolbar("first"), ["source", "split", "wysiwyg", "diagrams", "diagram"])
        XCTAssertEqual(try json("first.md")["mode"] as? String, "source", "nothing was chosen yet")
        XCTAssertEqual(try pressed("first"), ["source"])
        XCTAssertEqual(try pressed("clicked"), ["split"])
        XCTAssertEqual(try pressed("again"), ["split"], "a click on the current mode does not turn its button off")
        XCTAssertEqual(try toolbar("txt"), [])
        XCTAssertEqual(try toolbar("txt-on"), ["source", "split", "wysiwyg", "diagrams", "diagram"])
        XCTAssertEqual(try json("second.md")["mode"] as? String, "split")

        try launch([pause(300), open(files[3]), md("third"), ["op": "select-tab", "index": 1], ui("txt-restart")])
        XCTAssertEqual(try json("third.md")["mode"] as? String, "split", "the choice outlives the app")
        XCTAssertEqual(try toolbar("txt-restart"), ["source", "split", "wysiwyg", "diagrams", "diagram"])
    }

    // AC-C2: kill -9 keeps modes, the width of the panel and the carets.
    func testModesAndWidthSurviveKill9() throws {
        let a = try file("a.md", "# a\n\ntext"), b = try file("b.md", "# b\n\ntext"), c = try file("c.md", "# c\n\n**text**")
        let steps = { (run: String) -> [[String: Any]] in
            [["op": "select-tab", "index": 0], self.ui(run + "-a"), self.md(run + "-a"),
             ["op": "select-tab", "index": 1], self.ui(run + "-b"), self.md(run + "-b"),
             ["op": "select-tab", "index": 2], self.state("\"formatted\":true"), self.ui(run + "-c"), self.md(run + "-c")]
        }
        try launch([open(a), command("mode-split"), ["op": "panel-drag", "size": 310], ["op": "select", "range": [5, 2]],
                    open(b), command("mode-source"), ["op": "select", "range": [6, 0]],
                    open(c), command("mode-wysiwyg"), ["op": "select", "range": [2, 1]], sessionWritten] + steps("before")
                    + [["op": "mark", "path": path("ready")], pause(60_000) /* killed meanwhile */], killWhen: "ready")
        try launch([pause(300)] + steps("after"))
        for run in ["before", "after"] {
            XCTAssertEqual(try json(run + "-a.md")["mode"] as? String, "split", run)
            XCTAssertEqual(try json(run + "-b.md")["mode"] as? String, "source", run)
            XCTAssertEqual(try XCTUnwrap(panel(run + "-a")["width"] as? Double), 310, accuracy: 1, run)
            XCTAssertEqual(try json(run + "-a.ui")["selection"] as? [Int], [5, 2], run)
            XCTAssertEqual(try json(run + "-b.ui")["selection"] as? [Int], [6, 0], run)
            XCTAssertEqual(try json(run + "-c.md")["mode"] as? String, "wysiwyg", run)
            XCTAssertEqual(try json(run + "-c.ui")["selection"] as? [Int], [2, 1], run)
            XCTAssertEqual(try json(run + "-c.ui")["shownText"] as? String, "# c\n\ntext", run)
        }
    }

    // FR-C5: a closed tab comes back by ⌘⇧T with its mode, the width of its panel and the plugin enabled by hand.
    func testReopenedTabKeepsItsMode() throws {
        try launch([open(try file("other.md", "o")), open(try file("a.txt", "# a")), ["op": "attachPlugin", "name": id],
                    command("mode-split"), ["op": "panel-drag", "size": 310], pause(100), ui("before"),
                    ["op": "action", "name": "closeTab:"], pause(200), ui("closed"),
                    ["op": "action", "name": "reopenClosedTab:"], pause(300), ui("after"), md("after")])
        XCTAssertEqual(try toolbar("closed"), ["source", "split", "wysiwyg", "diagrams", "diagram"], "the other tab")
        XCTAssertEqual(try panel("closed")["visible"] as? Bool, false)
        XCTAssertEqual(try json("after.md")["mode"] as? String, "split")
        XCTAssertEqual(try XCTUnwrap(panel("after")["width"] as? Double), try XCTUnwrap(panel("before")["width"] as? Double), accuracy: 1)
        XCTAssertEqual(try pressed("after"), ["split"])
    }

    // AC-C4: a round of modes changes no byte of any file and does not mark it as changed.
    func testModesDoNotChangeFiles() throws {
        let table = "| a | b\n|--|:-:|\n|  ragged| x | y |\n|broken\n"
        let text = "Heading\n=======\n\n# Title #  \n\n*a* _b_ **c** __d__\t\n\n==e f== a==b and c==d\n\nterm\n:   one\n\n    > two\n: three  \n~ four\n\n\(table)\n<div>\n<b>html\n\n```\ncode  \n"
        var files: [(URL, Data)] = []
        func add(_ name: String, _ data: Data) throws {
            let url = root.appendingPathComponent(name)
            try data.write(to: url)
            files.append((url, data))
        }
        try add("lf.md", Data(text.utf8))
        try add("crlf.md", Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8))
        try add("cr.md", Data(text.replacingOccurrences(of: "\n", with: "\r").utf8))
        try add("bom.md", Data([0xEF, 0xBB, 0xBF]) + Data((text + "привет").utf8))
        try add("no-newline.md", Data("a\n\n- б".utf8))
        try add("cp1251.md", try XCTUnwrap("# Заголовок\r\n\r\nПривет, это текст в старой кодировке.\r\n".data(using: .windowsCP1251)))
        var steps: [[String: Any]] = []
        for (i, f) in files.enumerated() {
            steps += [open(f.0), command("mode-split"), until("document.querySelector('main').children.length > 0", "true"),
                      command("mode-next"), state("\"formatted\":true"), md("\(i)")] + [[String: Any]](repeating: ["op": "command", "name": "moveDown:"], count: 30) + [["op": "scroll", "at": 1],
                      command("mode-next"), ui("\(i)"), command("mode-next"), command("mode-next"), ["op": "save"]]
        }
        try launch(steps)
        for (i, f) in files.enumerated() {
            XCTAssertEqual(try json("\(i).md")["mode"] as? String, "wysiwyg")
            let s = try json("\(i).ui")
            XCTAssertEqual(s["dirty"] as? Bool, false, f.0.lastPathComponent)
            XCTAssertEqual(s["canUndo"] as? Bool, false, f.0.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: f.0), f.1, f.0.lastPathComponent)
        }
    }

    // AC-C5: modes are not a part of the Undo history.
    func testUndoAfterAModeChange() throws {
        try launch([open(try file("a.md", "start ")), ["op": "select", "range": [6, 0]], ["op": "type", "text": "word"],
                    command("mode-next"), command("mode-next"), command("mode-next"), ["op": "action", "name": "undo:"], ui("s"), md("s")])
        XCTAssertEqual(try json("s.ui")["text"] as? String, "start ")
        XCTAssertEqual(try json("s.md")["mode"] as? String, "source")
    }

    // AC-C6: turning the plugin off leaves the plain text, turning it on brings the split back.
    func testDisableAndEnable() throws {
        try launch([open(try file("a.md", "# a")), ["op": "type", "text": "x"], command("mode-split"), ["op": "panel-drag", "size": 300],
                    until("document.querySelector('h1') !== null || document.body.textContent", "x"),
                    ["op": "disablePlugin", "name": id], ui("off"),
                    ["op": "enablePlugin", "name": id], pause(200), ui("on"), until("document.body.textContent", "x# a")])
        let off = try json("off.ui"), on = try json("on.ui")
        XCTAssertEqual(try panel("off")["visible"] as? Bool, false)
        XCTAssertEqual(try toolbar("off"), [])
        XCTAssertFalse("\(try XCTUnwrap(off["menu"]))".contains("Сплит"))
        XCTAssertEqual(off["text"] as? String, "x# a")
        XCTAssertEqual(off["canUndo"] as? Bool, true)
        XCTAssertEqual(try panel("on")["width"] as? Double ?? 0, 300, accuracy: 1)
        XCTAssertEqual(on["canUndo"] as? Bool, true)
    }

    // AC-C7, FR-C9, 24: a large document opens as source; its preview comes by the button, and the reason is in words.
    func testLargeDocument() throws {
        let big = try file("big.md", String(repeating: "- item of a list\n", count: 125_000)) // 2.1M
        let small = try file("small.md", "x")
        try launch([open(small), command("mode-split"), open(big), pause(200), md("opened"), ui("opened"),
                    command("mode-split"), pause(400), md("split"),
                    // WYSIWYG is left out of the round and cannot be chosen.
                    command("mode-next"), command("mode-next"), md("next"), command("mode-wysiwyg"), ["op": "toolbarClick", "name": "wysiwyg"], md("no"),
                    ["op": "type", "text": "new\n\n"], pause(400), md("typed"),
                    command("test-press", "refresh"), state("\"sections\":251", timeout: 40), // "new" and pieces of 500 items
                    state("\"busy\":false", timeout: 40), md("shown"), until("document.querySelector('p').textContent", "new")])
        XCTAssertEqual(try json("opened.md")["mode"] as? String, "source", "though the last choice is the split")
        XCTAssertEqual(try json("opened.md")["last"] as? String, "split")
        XCTAssertEqual(try toolbar("opened"), ["source", "split", "wysiwyg", "big", "diagrams", "diagram"])
        let button = try XCTUnwrap((json("opened.ui")["toolbar"] as? [[String: Any]])?.first { $0["id"] as? String == "wysiwyg" })
        XCTAssertEqual(button["enabled"] as? Bool, false)
        for s in ["next", "no"] { XCTAssertEqual(try json(s + ".md")["mode"] as? String, "split", s) }
        XCTAssertEqual(try json("no.md")["last"] as? String, "split")
        for s in ["split", "typed"] {
            let s = try json(s + ".md")
            XCTAssertEqual(s["sections"] as? Int, 0)
            XCTAssertEqual(s["refresh"] as? Bool, true)
            XCTAssertTrue((s["strip"] as? String ?? "").contains("больше 2 млн"), "\(s)")
        }
    }

    // A long list goes to the page in pieces of 500 items, which must look and work as one list.
    func testLongListLooksLikeOne() throws {
        let text = "before\n\n" + String(repeating: "3. [ ] item\n", count: 1200) + "\nafter"
        let rect = { (i: Int) in "document.querySelectorAll('li')[\(i)].getBoundingClientRect()" }
        try launch([open(try file("a.md", text)), command("mode-split"), until("document.body.textContent", "after"), md("s"),
                    eval("[...document.querySelectorAll('ol')].map(l => l.start).join()", "starts"),
                    eval("\(rect(500)).top - \(rect(499)).bottom", "gap"),
                    eval("document.querySelectorAll('p')[1].getBoundingClientRect().top - \(rect(1199)).bottom > 5", "end"),
                    eval("document.querySelectorAll('input')[1100].click()", "click"), pause(300), ui("clicked")])
        XCTAssertEqual(try json("s.md")["sections"] as? Int, 5)
        XCTAssertEqual(try value("starts"), "\"3,503,1003\"")
        XCTAssertEqual(try XCTUnwrap(Double(value("gap"))), 0, accuracy: 0.1)
        XCTAssertEqual(try value("end"), "true")
        let lines = try XCTUnwrap(json("clicked.ui")["text"] as? String).components(separatedBy: "\n")
        XCTAssertEqual(lines.indices.filter { lines[$0].contains("[x]") }, [1102])
    }

    // IVZH-282: the same for a long definition list, and both sides scroll together in it.
    func testLongDefinitionList() throws {
        let text = "before\n\n" + (0..<1200).map { "term \($0)\n: words about it\n\n" }.joined() + "# after\n\n" + String(repeating: "end\n\n", count: 60)
        let rect = { (i: Int, tag: String) in "document.querySelectorAll('\(tag)')[\(i)].getBoundingClientRect()" }
        let top = "[...document.querySelectorAll('dt')].find(t => t.getBoundingClientRect().bottom > 1).textContent + '.'"
        var steps = [open(try file("a.md", text)), command("mode-split"), until("document.querySelectorAll('dt').length", "1200"),
                     eval("document.querySelectorAll('dl').length", "lists"),
                     eval("Math.abs((\(rect(500, "dt")).top - \(rect(499, "dd")).bottom) - (\(rect(499, "dt")).top - \(rect(498, "dd")).bottom)) < 0.1", "gap"),
                     eval("\(rect(3, "dd")).left > \(rect(3, "dt")).left && +getComputedStyle(document.querySelector('dt')).fontWeight > 500", "look")]
        for n in [3, 499, 500, 501, 1100, 620] {
            steps += [["op": "scroll-text", "range": [(text as NSString).range(of: "term \(n)\n").location, 0]], until(top, "term \(n).")]
        }
        for n in [700, 1000, 999, 40] { steps += [eval("scrollBy(0, \(rect(n, "dt")).top)", "x"), state("\"first\":\"term \(n)\"")] }
        try launch(steps)
        XCTAssertEqual(try value("lists"), "3")
        XCTAssertEqual(try value("gap"), "true")
        XCTAssertEqual(try value("look"), "true")
    }

    // 21: the split does not make keys slower as the text grows. Opening the panel once laid out the whole text, and TextKit
    // then moved every paragraph at each key: 90 ms here instead of 3.
    func testTypingInALongDocumentInTheSplit() throws {
        let long = try file("long.md", String(repeating: "- item of a list\n", count: 100_000)) // 1.7M
        // The pause: typing begins while the page is still being filled, as it is with a person.
        try launch([open(long), command("mode-split"), pause(1500), md("split"),
                    ["op": "bench", "count": 40, "at": 0.5, "intervalMs": 30, "path": path("bench.json")]])
        XCTAssertEqual(try json("split.md")["mode"] as? String, "split")
        XCTAssertLessThan(try XCTUnwrap(json("bench.json")["latencyMedianMs"] as? Double), 30)
    }

    // FR-C7, 6: "Save As" attaches and detaches; the view does not change in the middle of the work.
    func testSaveAsAnotherName() throws {
        let start = try file("a.md", "text")
        try launch([open(start), command("mode-split"), md("0"),
                    ["op": "save-as", "path": path("b.txt")], pause(100), ui("1"),
                    ["op": "save-as", "path": path("c.md")], pause(100), ui("2"), md("2"),
                    ["op": "new"], ["op": "type", "text": "x"], ["op": "save-as", "path": path("d.md")], pause(100), md("3"),
                    ["op": "new"], ["op": "attachPlugin", "name": id], md("4"),
                    ["op": "save-as", "path": path("e.md")], pause(100), ["op": "save-as", "path": path("e.txt")], pause(100), ui("5")])
        XCTAssertEqual(try json("0.md")["mode"] as? String, "split")
        XCTAssertEqual(try toolbar("1"), [])
        XCTAssertEqual(try panel("1")["visible"] as? Bool, false)
        XCTAssertEqual(try json("2.md")["mode"] as? String, "source", "though this tab was in the split before")
        XCTAssertEqual(try panel("2")["visible"] as? Bool, false)
        XCTAssertEqual(try json("3.md")["mode"] as? String, "source")
        XCTAssertEqual(try json("3.md")["last"] as? String, "split", "only the user's choice counts")
        XCTAssertEqual(try json("4.md")["mode"] as? String, "split", "enabled by hand: the last chosen mode")
        XCTAssertEqual(try toolbar("5"), ["source", "split", "wysiwyg", "diagrams", "diagram"], "enabled by hand stays with any name")
    }

    // FR-C6, 7: the caret's line stays on the screen; if it was not there, the first line stays.
    func testModeChangeKeepsThePlace() throws {
        let long = (0..<300).map { "\($0) " + String(repeating: "long line ", count: 30) }.joined(separator: "\n")
        let caret = (long as NSString).range(of: "\n150 ").location + 5
        try launch([open(try file("a.md", long)), ["op": "scroll", "at": 0.5], ui("far-0"), command("mode-split"), ui("far-1"),
                    command("mode-source"), ["op": "select", "range": [caret - 1, 0]],
                    ["op": "command", "name": "moveRight:"], pause(100), ui("near-0"),
                    command("mode-split"), ui("near-1"), command("mode-source"), ui("near-2")])
        func visible(_ s: String) throws -> NSRange {
            let r = try XCTUnwrap(json(s + ".ui")["visibleRange"] as? [Int])
            return NSRange(location: r[0], length: r[1])
        }
        // Lines of a paragraph wrap at other places now: the line on top is the one with the old first character.
        let first = try visible("far-0").location, now = try visible("far-1")
        XCTAssertTrue(now.location <= first && first < now.location + 150, "\(now) \(first)")
        XCTAssertTrue(try visible("near-0").contains(caret), "an arrow key brings the caret to the screen")
        XCTAssertTrue(try visible("near-1").contains(caret))
        XCTAssertTrue(try visible("near-2").contains(caret))
    }

    // 8: a panel that another plugin put over the preview moves only this tab to the source.
    func testAnotherPluginTakesThePanel() throws {
        let fixture = try cFixture()
        try launch([["op": "installPlugin", "path": fixture.path], open(try file("a.md", "a")), command("mode-split"),
                    ["op": "pluginCommand", "name": "dev.znotes.fixture/panel-side-right"], pause(100), ui("a"), md("a"),
                    open(try file("b.md", "b")), md("b")])
        XCTAssertEqual(try json("a.md")["mode"] as? String, "source")
        XCTAssertEqual(try pressed("a").filter { ["source", "split", "wysiwyg"].contains($0) }, ["source"])
        XCTAssertEqual(try json("b.md")["mode"] as? String, "split")
    }

    // 9, NFR-3: restored tabs are not read from the disk by the plugin, and there is no web view without a split.
    func testRestoredTabsAreNotRead() throws {
        let files = try (0..<20).map { try file("\($0).md", "# \($0)\n\n**b**") }
        for mode in ["source", "split", "wysiwyg"] {
            try launch([open(files[0]), command("mode-" + mode)] + files.dropFirst().map(open) + [pause(300)], env: ["ZNOTES_SUPPORT_DIR": path(mode)])
            try launch([pause(500), ui(mode), md(mode), ["op": "select-tab", "index": 3], pause(300), ui(mode + "-next"), md(mode + "-next")],
                       env: ["ZNOTES_SUPPORT_DIR": path(mode)])
            XCTAssertEqual(try json(mode + ".ui")["tabsReadFromDisk"] as? Int, 1, mode)
            XCTAssertEqual(try json(mode + "-next.ui")["tabsReadFromDisk"] as? Int, 2, mode)
            XCTAssertEqual(try json(mode + ".md")["tabs"] as? Int, 20, mode)
            XCTAssertEqual(try json(mode + "-next.md")["mode"] as? String, mode)
            if mode == "source" { XCTAssertEqual(try json(mode + ".md")["pages"] as? Int, 0) }
        }
        XCTAssertEqual(try json("wysiwyg.ui")["shownText"] as? String, "# 19\n\nb", "formatted")
        XCTAssertEqual(try json("wysiwyg-next.ui")["shownText"] as? String, "# 3\n\nb", "formatted when it is shown")
    }

    // More than four tabs in the split: only four web views live, and an old tab shows its page again at the same place.
    func testPagesOfOldTabsAreMadeAgain() throws {
        let long = (0..<200).map { "paragraph \($0)" }.joined(separator: "\n\n")
        let files = try (0..<6).map { try file("\($0).md", "# file \($0)\n\n" + long) }
        try launch([open(files[0]), command("mode-split"), until("document.body.textContent", "file 0"),
                    until("(scrollTo(0, 2000), scrollY)", "2000"), pause(300)]
            + files.dropFirst().flatMap { [open($0), until("document.querySelector('h1').textContent", "file")] }
            + [md("six"), ["op": "select-tab", "index": 0], until("document.body.textContent", "file 0"), until("scrollY", "2000")])
        XCTAssertEqual(try json("six.md")["pages"] as? Int, 4)
    }

    // MARK: Contents

    // AC-S1 (the structure itself is a unit test), FR-S5, FR-S6: the page has what the document says, code has colors.
    func testDialectOnThePage() throws {
        let text = try String(contentsOf: packageRoot.appendingPathComponent("plugins/markdown/tests/reference.md"), encoding: .utf8)
        let code = ["html": "<b>x</b>", "js": "const a = 1", "ts": "let a: number = 1", "rust": "fn a() {}", "go": "func a() {}",
                    "python": "def a(): pass", "sql": "select 1 from t", "json": "{\"a\": 1}", "unknown": "let a = 1"]
        let blocks = code.map { "```\($0.key)\n\($0.value)\n```" }.joined(separator: "\n\n")
        try launch([open(try file("code.md", blocks)), command("mode-split"), until("document.querySelectorAll('pre').length", "9"),
                    until("[...document.querySelectorAll('pre')].filter(p => p.querySelector('[class^=hljs-]')).length", "8"),
                    open(try file("a.md", text)), until("document.querySelectorAll('table').length", "1"),
                    // The image is looked for on the disk; its frame comes later than the text.
                    until("document.querySelectorAll('.img').length", "1"), eval("""
                    (() => { const q = (s) => document.querySelectorAll(s).length;
                      return [q('h1'), q('h2'), q('ul ul ol'), q('del'), q('td[align=center] strong'), q('input:checked'),
                              q('input:not(:checked)'), q('input:not(:disabled)'), q('blockquote blockquote'), q('kbd'), q('.img')] })()
                    """, "counts"), eval("document.querySelector('pre').textContent", "yaml")])
        XCTAssertEqual(try value("counts"), "[1,1,1,1,1,1,1,2,1,1,1]")
        XCTAssertTrue(try value("yaml").contains("title: Reference"))
    }

    // AC-S7, FR-S16, 15: nothing from the document runs or loads. A local server counts requests.
    func testHostileHTML() throws {
        let server = try CountingServer()
        let u = "http://127.0.0.1:\(server.port)"
        let html = """
        <meta http-equiv="refresh" content="0; url=\(u)/meta">

        <link rel="stylesheet" href="\(u)/link"><link rel="dns-prefetch" href="\(u)">

        <style>@import "\(u)/style"; body { display: none }</style>

        <div style="background: url(\(u)/inline)">styled</div>

        <form action="\(u)/form"><input name="q"><button>send</button>text of the form</form>

        <svg><image href="\(u)/svg"/></svg><math><mi>x</mi></math>

        <img src="\(u)/img" srcset="\(u)/srcset 2x" onerror="document.title='img'" alt="picture">

        ![remote](\(u)/markdown.png)

        <script>document.title='script'; fetch('\(u)/script')</script>

        <iframe src="\(u)/iframe"></iframe><object data="\(u)/object"></object><embed src="\(u)/embed">

        <video src="\(u)/video" poster="\(u)/poster"></video><audio src="\(u)/audio"></audio>

        <a href=" java&#x0A;script:document.title='link'" onclick="document.title='click'">bad link</a> [x](javascript:document.title=1)

        <a href="\(u)/ping" ping="\(u)/ping">good link</a>

        <details open><summary onmouseover="document.title='over'">sum</summary>inside <b>bold</b> H<sub>2</sub>O</details>

        <div><p>unclosed

        after **unclosed**
        """
        try launch([open(try file("a.md", html)), command("mode-split"), until("document.body.textContent", "after unclosed"),
                    eval("[...new Set([...document.querySelectorAll('main *')].map(e => e.localName))].sort().join(' ')", "tags"),
                    eval("[...new Set([...document.querySelectorAll('main *')].flatMap(e => e.getAttributeNames()))].sort().join(' ')", "attributes"),
                    eval("document.querySelectorAll('a').forEach(a => a.click()), document.title", "title"),
                    eval("document.querySelector('main').lastElementChild.textContent.trim()", "last"),
                    eval("[document.body.textContent.includes('text of the form'), getComputedStyle(document.body).display].join()", "form"),
                    pause(700), md("s")])
        let tags = Set(try value("tags").trimmingCharacters(in: ["\""]).split(separator: " ").map(String.init))
        XCTAssertEqual(tags, ["a", "b", "button", "code", "details", "div", "p", "span", "strong", "sub", "summary"])
        let attributes = Set(try value("attributes").trimmingCharacters(in: ["\""]).split(separator: " ").map(String.init))
        XCTAssertEqual(attributes.subtracting(["aria-label", "class", "data-l", "data-n", "data-open", "href", "open", "role", "tabindex", "type"]), [])
        XCTAssertEqual(try value("title"), "\"\"")
        XCTAssertEqual(try value("last"), "\"after unclosed\"", "an unclosed tag ends with its block")
        XCTAssertEqual(try value("form"), "\"true,block\"")
        XCTAssertEqual(try json("s.md")["opened"] as? [String], [u + "/ping"], "only a click on a web link opens something")
        XCTAssertEqual(server.stop(), 0, "requests")
    }

    // IVZH-285: alerts have a bar and a title of one color, another one for every kind, in both themes. A title of the author is
    // only a text, and `data-alert` of the author has one of the five values.
    func testAlerts() throws {
        let text = """
        > [!NOTE]
        > one

        > [!TIP]

        > [!IMPORTANT]
        > ```mermaid
        > graph TD; A-->B
        > ```

        - item
          > [!warning] <img src=x onerror="document.title='img'"> **own**
          > > quote
          >
          > - list
          >
          > ```js
          > let a
          > ```

        > [!CAUTION]
        > five

        > [!NOPE]
        > plain

        <blockquote data-alert="evil">bad</blockquote>

        <blockquote data-alert="tip" class="alert-title"><zn-alert>author</zn-alert></blockquote>
        """
        let alerts = "[...document.querySelectorAll('[data-alert]')]"
        let colors = """
            \(alerts).slice(0, 5).map(a => { const t = a.querySelector('.alert-title');
              return [getComputedStyle(a).borderLeftColor === getComputedStyle(t).color, getComputedStyle(t).color, getComputedStyle(t).fontWeight].join(';') })
            """
        try launch([["op": "theme", "index": 1], open(try file("a.md", text)), command("mode-split"), until("document.querySelectorAll('.diagram img').length", "1"),
                    eval("\(alerts).map(a => a.dataset.alert).join()", "kinds"),
                    eval("[...document.querySelectorAll('.alert-title')].map(t => t.textContent).join('|')", "titles"),
                    eval("[document.title, document.querySelector('.alert-title').children.length, document.querySelectorAll('blockquote').length].join()", "rest"),
                    eval("(b => [b.hasAttribute('data-alert'), b.textContent].join())([...document.querySelectorAll('blockquote')].find(b => b.textContent === 'bad'))", "bad"),
                    eval("(w => [!!w.closest('li'), !!w.querySelector('blockquote'), !!w.querySelector('li'), !!w.querySelector('pre')].join())(document.querySelector('[data-alert=warning]'))", "inside"),
                    eval("!!document.querySelector('[data-alert=important] .diagram img')", "diagram"),
                    eval(colors, "light"), ["op": "theme", "index": 2], until("matchMedia('(prefers-color-scheme: dark)').matches", "true"), eval(colors, "dark")])
        XCTAssertEqual(try value("kinds"), "\"note,tip,important,warning,caution,tip\"")
        XCTAssertEqual(try value("titles"), #""Примечание|Совет|Важно|<img src=x onerror=\"document.title='img'\"> **own**|Осторожно""#)
        XCTAssertEqual(try value("rest"), "\",0,9\"")
        XCTAssertEqual(try value("bad"), "\"false,bad\"")
        XCTAssertEqual(try value("inside"), "\"true,true,true,true\"")
        XCTAssertEqual(try value("diagram"), "true")
        var all = Set<String>()
        for theme in ["light", "dark"] {
            let found = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value(theme).utf8)) as? [String]).map { $0.components(separatedBy: ";") }
            XCTAssertEqual(found.map { [$0[0], $0[2]] }, Array(repeating: ["true", "600"], count: 5), theme)
            all.formUnion(found.map { $0[1] })
        }
        XCTAssertEqual(all.count, 10, "\(all)")
    }

    // 16: <details> with blank lines keeps its contents inside and stays open while its text changes.
    func testDetails() throws {
        let text = "<details>\n<summary>sum</summary>\n\nfirst\n\n- item\n\n</details>\n\nafter\n"
        try launch([open(try file("a.md", text)), command("mode-split"), until("document.querySelector('details')?.textContent", "item"),
                    eval("(document.querySelector('details').open = true, document.querySelector('details').textContent.includes('after'))", "after"),
                    ["op": "select", "range": [(text as NSString).range(of: "first").location, 0]], ["op": "type", "text": "very "],
                    until("document.querySelector('details').textContent", "very first"),
                    eval("document.querySelector('details').open", "open")])
        XCTAssertEqual(try value("after"), "false")
        XCTAssertEqual(try value("open"), "true")
    }

    // FR-S1, FR-S3, FR-S4, AC-S9, 11, 12: side, theme, text size, an empty document.
    func testSideThemeSizeAndEmptyDocument() throws {
        let colors = "[getComputedStyle(document.documentElement).backgroundColor, getComputedStyle(document.body).color].join(' ')"
        let size = "getComputedStyle(document.body).fontSize"
        try launch([open(try file("empty.md", "")), command("mode-split"), state("\"fresh\":true"), md("empty"),
                    ["op": "type", "text": "text"], until("document.body.textContent", "text"), ui("right"),
                    ["op": "panel-drag", "size": 280],
                    ["op": "pluginSettings", "name": id, "text": "{\"render_left\": true}"], pause(200), ui("left"), eval(size, "size-0"),
                    until("document.body.textContent", "text"),
                    ["op": "action", "name": "zoomIn:"], pause(200), eval(size, "size-1"),
                    ["op": "theme", "index": 2], until("matchMedia('(prefers-color-scheme: dark)').matches", "true"), eval(colors, "dark"),
                    ["op": "theme", "index": 1], until("matchMedia('(prefers-color-scheme: dark)').matches", "false"), eval(colors, "light")])
        XCTAssertEqual(try json("empty.md")["strip"] as? String, "")
        let right = try panel("right"), left = try panel("left")
        XCTAssertEqual(right["edge"] as? String, "right")
        XCTAssertEqual(try XCTUnwrap(right["width"] as? Double), try XCTUnwrap(right["editorWidth"] as? Double), accuracy: 3, "half")
        XCTAssertEqual(left["edge"] as? String, "left")
        XCTAssertEqual(try XCTUnwrap(left["width"] as? Double), 280, accuracy: 1)
        XCTAssertEqual(try value("size-0"), "\"13px\"")
        XCTAssertNotEqual(try value("size-1"), "\"13px\"")
        XCTAssertEqual(try value("dark"), "\"rgb(30, 30, 30) rgb(230, 230, 230)\"")
        XCTAssertEqual(try value("light"), "\"rgb(255, 255, 255) rgb(31, 35, 40)\"")
    }

    // The margins of the editor are in the page too, but not less than 20 points; the text keeps 160.
    func testMarginsOfThePage() throws {
        let place = "(() => { const s = document.querySelector('main > div'), c = getComputedStyle(s); "
            + "return [parseFloat(c.paddingLeft), parseFloat(c.paddingRight), s.getBoundingClientRect().left, "
            + "document.documentElement.clientWidth - s.getBoundingClientRect().right].join(' ') })()"
        let text = "document.querySelector('main > div p').getBoundingClientRect()"
        func margin(_ n: Int) -> [String: Any] {
            ["op": "write-file", "path": path("support/settings.json"), "text": #"{"settingsVersion":1,"colors":{},"textMargin":\#(n)}"#]
        }
        let padding = "getComputedStyle(document.querySelector('main > div')).paddingLeft"
        try launch([["op": "window-width", "size": 1200], open(try file("a.md", String(repeating: "word ", count: 500) + "\n\n# B\n")),
                    command("mode-split"), until("document.body.textContent", "word"), eval(place, "default"),
                    margin(60), until(padding, "60px"), eval(place, "60"),
                    margin(400), until("\(text).width < 162", "true"), eval("\(text).width", "narrow"),
                    margin(0), until(padding, "20px"), eval(place, "0"),
                    margin(60), until(padding, "60px"), sessionWritten])
        XCTAssertEqual(try value("default"), "\"20 20 0 0\"")
        XCTAssertEqual(try value("60"), "\"60 60 0 0\"")
        XCTAssertEqual(try value("0"), "\"20 20 0 0\"")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(Double(value("narrow"))), 159.9)
        // After a restart the page has them from the start.
        try launch([until(padding, "60px")])
    }

    // The column of the editor is in the page too: the text in the middle, and wide blocks around it.
    func testColumnOfThePage() throws {
        let russian = "Заметки часто растут сами собой: сначала это одна строка, потом список, а через месяц целая страница, которую хочется "
            + "прочитать спокойно и до конца. Длинные строки мешают: глаз теряет начало следующей, и приходится водить пальцем по экрану. "
        let english = "Notes tend to grow on their own: first there is a single line, then a list, and a month later a whole page that one "
            + "would like to read calmly to the end. Long lines get in the way: the eye loses the start of the next one all the time. "
        _ = try png("wide.png", 1000, 40)
        let code = String(repeating: "c", count: 110), cell = " a cell with quite a lot of text in it |"
        let nodes = (0..<14).map { "N\($0)[some words \($0)]" }.joined(separator: "-->")
        let text = """
            \(String(repeating: russian, count: 4))

            \(String(repeating: english, count: 4))

            ```
            \(code)
            ```

            |\(String(repeating: cell, count: 3))
            |-|-|-|
            |\(String(repeating: cell, count: 3))

            ![](wide.png)

            ```mermaid
            graph LR; \(nodes)
            ```

            | a |
            |---|

            - item

              ```
              \(code)
              ```

              ![](wide.png)

            > ![](wide.png)
            """
        func settings(_ keys: String) -> [String: Any] {
            ["op": "write-file", "path": path("support/settings.json"), "text": #"{"settingsVersion":1,"colors":{}\#(keys)}"#]
        }
        // [left, width] of the first paragraph; the characters in its full rows, on the average.
        let place = "(() => { const p = document.querySelector('main > div > p').getBoundingClientRect(); return [p.left, p.width, document.documentElement.clientWidth].join(' ') })()"
        let rows = """
            [...document.querySelectorAll('main > div > p')].slice(0, 2).map((p) => {
              const t = p.firstChild, r = document.createRange(), rows = [];
              let top = -99;
              for (let i = 0; i < t.length; i++) {
                r.setStart(t, i); r.setEnd(t, i + 1);
                const y = r.getBoundingClientRect().top;
                if (Math.abs(y - top) > 5) { rows.push(0); top = y; }
                rows[rows.length - 1]++;
              }
              rows.pop();
              return rows.reduce((a, b) => a + b) / rows.length;
            }).join(' ')
            """
        // Distance of the middles from that of the page, and what is wider than the column.
        let blocks = """
            (() => { const all = document.documentElement, column = document.querySelector('main > div > p').getBoundingClientRect();
              return ['main > div > pre', 'main > div > table', 'main > div > .lone', 'main > div > .diagram', 'main > div:nth-of-type(7) table',
                'li pre', 'li img', 'blockquote img'].map((s) => {
                const e = document.querySelector(s), b = e.getBoundingClientRect(), off = Math.abs(b.left + b.right - all.clientWidth) / 2;
                return [b.width > column.width + 1 ? 'wide' : b.left >= column.left - 1 && b.right <= column.right + 1 ? 'in' : 'out',
                  off < 2 ? 'middle' : 'side', e.scrollWidth > e.clientWidth + 1 ? 'scrolls' : 'whole'].join(',');
              }).join(' ') + (all.scrollWidth > all.clientWidth ? ' page scrolls' : '') })()
            """
        let column = #","limitMarkdownWidth":true,"markdownWidthUnit":"#, isColumn = "document.documentElement.className"
        try launch([["op": "window-width", "size": 2560], open(try file("a.md", text)), command("mode-split"), until("document.body.textContent", "item"),
                    until("[...document.images].filter((i) => i.naturalWidth > 900).length >= 4", "true", timeout: 60), eval(place, "default"),
                    settings(column + #""percent""#), until(isColumn, "column"), eval(place, "percent"),
                    settings(column + #""characters""#), until("getComputedStyle(document.documentElement).getPropertyValue('--column')", "80"),
                    eval(rows, "rows"), eval(blocks, "blocks"),
                    ["op": "window-width", "size": 900], pause(500), eval(place, "narrow"), eval(blocks, "narrow-blocks"),
                    ["op": "window-width", "size": 2560], settings(""), until("document.documentElement.className === ''", "true"), pause(300), eval(place, "again")])
        func numbers(_ name: String) throws -> [Double] {
            try value(name).trimmingCharacters(in: ["\""]).split(separator: " ").compactMap { Double($0) }
        }
        let percent = try numbers("percent")
        XCTAssertEqual(percent[1], 0.6 * percent[2], accuracy: 1)
        XCTAssertEqual(percent[0], 0.2 * percent[2], accuracy: 1)
        let average = try numbers("rows")
        XCTAssertEqual(average.count, 2)
        for n in average { XCTAssertTrue((64...96).contains(n), "\(average)") }
        let all = try value("blocks").trimmingCharacters(in: ["\""]).split(separator: " ").map(String.init)
        XCTAssertEqual(all.prefix(3), ["wide,middle,whole", "wide,middle,whole", "wide,middle,whole"], "\(all)")
        XCTAssertTrue(all.count == 8 && all[3].hasPrefix("wide,middle"), "\(all)")
        XCTAssertTrue(all.dropFirst(4).allSatisfy { $0.hasPrefix("in,") }, "\(all)")
        let narrow = try numbers("narrow")
        XCTAssertEqual(narrow[0], 20, accuracy: 1)
        XCTAssertEqual(narrow[1], narrow[2] - 40, accuracy: 1)
        XCTAssertFalse(try value("narrow-blocks").contains("page scrolls"))
        XCTAssertFalse(try value("narrow-blocks").contains("wide"))
        XCTAssertEqual(try value("again"), try value("default"))
    }

    // A script of a test never runs in the empty document that is there while the page loads.
    func testAScriptWaitsForThePage() throws {
        try launch([open(try file("a.md", "text")), command("mode-split"), eval("document.querySelector('main') !== null", "main")])
        XCTAssertEqual(try value("main"), "true")
    }

    // FR-S2, 13, 25: the preview can be selected and copied but not edited; the keyboard goes there and back.
    func testSelectionCopyAndFocus() throws {
        // Not the clipboard: it belongs to the whole machine.
        let board = NSPasteboard(name: NSPasteboard.Name("znotes-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        try launch([open(try file("a.md", "**copy me**")), command("mode-split"), until("document.body.textContent", "copy me"),
                    command("focus-render"), ui("inside"),
                    eval("(getSelection().selectAllChildren(document.querySelector('strong')), getSelection().toString())", "selected"), pause(200),
                    ["op": "action", "name": "copy:"], pause(300),
                    ["op": "action", "name": "paste:"], ["op": "action", "name": "cut:"], ["op": "action", "name": "delete:"], pause(200),
                    eval("document.querySelector('main').textContent.trim()", "after"),
                    eval("document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }))", "escape"), pause(200), ui("back")],
                   env: ["ZNOTES_TEST_PASTEBOARD": board.name.rawValue])
        XCTAssertTrue((try json("inside.ui")["focus"] as? String ?? "").contains("WKWebView"))
        XCTAssertEqual(try value("selected"), "\"copy me\"")
        XCTAssertEqual(board.string(forType: .string), "copy me")
        XCTAssertEqual(try value("after"), "\"copy me\"")
        XCTAssertFalse((try json("back.ui")["focus"] as? String ?? "WKWebView").contains("WKWebView"))
        XCTAssertEqual(try json("back.ui")["text"] as? String, "**copy me**")
    }

    /// The test above copies in the page. If the keyboard stays in the editor, that must not reach the user's clipboard either.
    func testPasteboardOfTheTestsIsUsedByTheEditorToo() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("znotes-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let env = ["ZNOTES_TEST_PASTEBOARD": board.name.rawValue]
        let url = try file("a.txt", "one two\none two")
        // A plain selection goes through AppKit.
        try launch([open(url), ["op": "select", "range": [0, 3]], ["op": "action", "name": "copy:"]], env: env)
        XCTAssertEqual(board.string(forType: .string), "one")
        // The editor of a restored tab, with a block: through `ZTextView.pasteboard`.
        try launch([["op": "block", "range": [0, 4, 1, 7]], ["op": "action", "name": "copy:"]], env: env)
        XCTAssertEqual(board.string(forType: .string), "two\ntwo")
        try launch([["op": "action", "name": "copyPath:"]], env: env)
        XCTAssertEqual(board.string(forType: .string).map { URL(fileURLWithPath: $0).lastPathComponent }, "a.txt")
    }

    // MARK: Updating

    // AC-S2, 14: every way to change the text reaches the page; other blocks stay the same nodes, the place stays too.
    func testEveryChangeReachesThePage() throws {
        let text = (0..<200).map { "paragraph \($0)" }.joined(separator: "\n\n")
        let at = (text as NSString).range(of: "paragraph 100\n").location // on the screen below the first line
        let top = "(() => { const e = [...document.querySelectorAll('p')].find(p => p.getBoundingClientRect().bottom > 0); return e.textContent + ' ' + Math.round(e.getBoundingClientRect().top) })()"
        try launch([open(try file("a.md", text)), command("mode-split"), until("document.querySelectorAll('p').length", "200"),
                    eval("(globalThis.kept = [...document.querySelectorAll('p')], scrollTo(0, 3000), 1)", "x"), pause(200), eval(top, "top-0"),
                    ["op": "select", "range": [at, 0]], ["op": "type", "text": "typed "], until("document.body.textContent", "typed paragraph 100"),
                    eval(top, "top-1"),
                    eval("[...document.querySelectorAll('p')].filter((p, i) => p !== kept[i]).length", "changed"),
                    ["op": "type", "text": "new\n\n"], until("document.querySelectorAll('p').length", "201"), eval(top, "top-2"),
                    ["op": "action", "name": "undo:"], until("document.body.textContent.includes('typed')", "false"),
                    ["op": "find", "path": "paragraph 1", "text": "changed 1"], ["op": "action", "name": "replaceAllMatches:"],
                    until("document.body.textContent", "changed 199"),
                    ["op": "block", "range": [0, 0, 4, 0]], ["op": "type", "text": "B"], until("document.body.textContent", "Bchanged 1"),
                    eval("[...document.querySelectorAll('p')].filter(p => kept.includes(p)).length > 50", "kept"),
                    ["op": "reload", "text": "from the disk"],
                    until("document.body.textContent", "from the disk"),
                    eval("document.querySelectorAll('p').length", "count")])
        XCTAssertEqual(try value("changed"), "1")
        XCTAssertEqual(try value("top-1"), try value("top-0"))
        XCTAssertEqual(try value("top-2"), try value("top-0"))
        XCTAssertEqual(try value("kept"), "true")
        XCTAssertEqual(try value("count"), "1")
    }

    // FR-S8, 22: during 5 s of typing without a pause the page is updated at least once a second.
    func testUpdatesDuringContinuousTyping() throws {
        let watch = """
        (globalThis.times = [performance.now()],
         new MutationObserver(() => times.push(performance.now())).observe(document.querySelector('main'), { childList: true, subtree: true }), 1)
        """
        try launch([open(try file("a.md", "x")), command("mode-split"), until("document.body.textContent", "x"), eval(watch, "x"),
                    ["op": "type", "text": String(repeating: "word ", count: 50), "intervalMs": 20],
                    eval("Math.max(...times.slice(1).map((t, i) => t - times[i]))", "gap"), eval("times.length", "count")])
        let gap = try XCTUnwrap(Double(try value("gap"))), count = try XCTUnwrap(Int(try value("count")))
        XCTAssertLessThan(gap, 1000)
        XCTAssertGreaterThanOrEqual(count, 5)
    }

    // MARK: Scrolling together

    /// About 5 000 lines: headings, long paragraphs, lists, tables and code, so that both sides have very different heights.
    private func longDocument() -> String {
        (0..<250).map { n in """
            ## Section \(n)

            \(String(repeating: "A long paragraph with **strong** words \(n). ", count: 1 + n % 12))

            - item \(n)
            - another
              - nested

            | Name | Value |
            |------|------:|
            | a\(n) | \(n) |
            | b\(n) | 2 |

            ```js
            const x\(n) = \(n);

            // needle\(n)
            ```



            """ }.joined(separator: "\n")
    }

    private func heading(_ n: Int) -> String { "[...document.querySelectorAll('h2')].find(h => h.textContent === 'Section \(n)')" }
    /// Where the heading is in the panel: 0 at the top, 1 at the bottom.
    private func height(_ n: Int) -> String { "\(heading(n)).getBoundingClientRect().top / innerHeight" }
    private func onTop(_ n: Int) -> [String: Any] { until("Math.abs(\(height(n)) - 0.12) < 0.13", "true") }
    private func scrollPage(_ n: Int) -> [String: Any] { eval("(scrollBy(0, \(heading(n)).getBoundingClientRect().top), scrollY)", "x") }
    private func sourceShows(_ n: Int) -> [String: Any] { state("\"first\":\"## Section \(n)\"") }
    private func scrollSource(_ text: String, _ n: Int) -> [String: Any] {
        ["op": "scroll-text", "range": [(text as NSString).range(of: "## Section \(n)\n").location, 0]]
    }

    // AC-S3, 26, 27: either side brings the other to the same heading, also after the panel changes its width, and to both
    // ends; the side that was scrolled does not move by itself.
    func testBothSidesScrollTogether() throws {
        let text = longDocument()
        let atEnd = "scrollY > 0 && scrollY >= document.documentElement.scrollHeight - innerHeight - 1"
        var steps = [open(try file("a.md", text)), command("mode-split"), until("document.querySelectorAll('h2').length", "250")]
        for n in [3, 120, 119, 240, 60] { steps += [scrollSource(text, n), onTop(n)] }
        steps += [ui("source-0"), pause(1000), ui("source-1")]
        for n in [5, 200, 199, 31, 100] { steps += [scrollPage(n), sourceShows(n)] }
        steps += [eval("scrollY", "page-0"), pause(1000), eval("scrollY", "page-1"), md("page")]
        // The page leads: both sides stay where they were.
        for width in [260, 520] { steps += [["op": "panel-drag", "size": width], onTop(100), sourceShows(100)] }
        steps += [scrollSource(text, 150), onTop(150), ["op": "panel-drag", "size": 300],
                  scrollSource(text, 151), onTop(151), scrollPage(77), sourceShows(77),
                  ["op": "command", "name": "moveToEndOfDocument:"], until(atEnd, "true"),
                  eval("scrollTo(0, 0)", "x"), state("\"first\":\"## Section 0\""),
                  eval("scrollTo(0, 1e9)", "x"), state("\"place\":\"End\""), ui("end"),
                  ["op": "command", "name": "moveToBeginningOfDocument:"], until("scrollY", "0"), until("\(atEnd)", "false")]
        try launch(steps)
        XCTAssertEqual(try json("source-1.ui")["visibleRange"] as? [Int], try json("source-0.ui")["visibleRange"] as? [Int])
        XCTAssertEqual(try value("page-1"), try value("page-0"))
        XCTAssertEqual(try json("page.md")["leader"] as? String, "Page")
        let end = try XCTUnwrap(json("end.ui")["visibleRange"] as? [Int])
        XCTAssertEqual(end[0] + end[1], (text as NSString).length)
    }

    // FR-S11: a panel that gets higher moves a page that stands at its end. The user did not scroll it: the source stays where
    // it is and still leads, and the page comes back with the old height.
    func testAHigherPanelDoesNotMoveTheSource() throws {
        let paragraphs = (0..<200).map { "paragraph \($0)\n\n" }.joined()
        let comment = "<!--\n" + (0..<80).map { "note \($0)\n" }.joined() + "-->\n" // lines that the page does not show
        let parts = (0..<120).map { n in "## Part \(n)\n\n" + String(repeating: "word\n", count: 40) + "\n" }.joined() // one paragraph
        let console: [String: Any] = ["op": "panel-size", "size": 300], toggle: [String: Any] = ["op": "console-toggle"]
        let window = { (by: Double) -> [String: Any] in ["op": "window-grow", "size": by] }
        for (name, text, line) in [("comment", paragraphs + comment, "paragraph 197"), ("parts", parts, "## Part 118")] {
            var steps = [open(try file("\(name).md", text)), command("mode-split"), until("document.body.textContent.length > 1000", "true"),
                         console, pause(300)]
            // The window gets lower first: it may be as high as the screen already.
            for (way, before, grow, shrink) in [("console", [], toggle, console), ("window", [toggle, window(-150)], window(150), window(-150))] {
                let n = "\(name)-\(way)"
                steps += before
                steps += [["op": "scroll-text", "range": [(text as NSString).range(of: line + "\n").location, 0]],
                          state("\"first\":\"\(line)\""), pause(300), eval("globalThis.y0 = scrollY", n + "-y0"), eval("globalThis.h0 = innerHeight", n + "-h0"),
                          // The pause: time for the source to follow the page, which it must not do.
                          grow, until("innerHeight > h0 + 100 && scrollY < y0 - 50", "true"), pause(300), md(n + "-high"), eval("innerHeight", n + "-h1"), eval("scrollY", n + "-y1"),
                          shrink, until("innerHeight === h0 && Math.abs(scrollY - y0) <= 1", "true"), pause(300), md(n + "-low"), eval("scrollY", n + "-y2")]
            }
            // The page leads: it still does.
            steps += [eval("scrollTo(0, 0)", "x"), state("\"place\":\"Top\""), eval("scrollTo(0, 1e9)", "x"), state("\"place\":\"End\""),
                      window(150), pause(700), md(name + "-page")]
            try launch(steps)
            for way in ["console", "window"] {
                let n = "\(name)-\(way)", number = { (s: String) in try XCTUnwrap(Double(self.value(n + s)), n + s) }
                XCTAssertGreaterThan(try number("-h1"), try number("-h0") + 100, n)
                XCTAssertLessThan(try number("-y1"), try number("-y0") - 50, "\(n): the page had to move")
                for s in ["-high", "-low"] {
                    XCTAssertEqual(try json(n + s + ".md")["first"] as? String, line, n + s)
                    XCTAssertEqual(try json(n + s + ".md")["leader"] as? String, "Source", n + s)
                }
                XCTAssertEqual(try number("-y2"), try number("-y0"), accuracy: 1, n)
            }
            XCTAssertEqual(try json(name + "-page.md")["leader"] as? String, "Page", name)
        }
    }

    // IVZH-275: a terminal with a height between two pixels moved the text at every opening.
    func testTheTerminalKeepsTheRowOfFormattedText() throws {
        let text = (0..<150).map { "## Part \($0)\n\n**bold** \(String(repeating: "word ", count: 60))\n\n- [ ] item\n\n" }.joined()
        let place = (text as NSString).range(of: "## Part 80\n").location, toggle: [String: Any] = ["op": "console-toggle"]
        let row = { (name: String) -> [String: Any] in ["op": "top-state", "path": self.path(name + ".json")] }
        var steps = [open(try file("a.md", text)), command("mode-wysiwyg"), state("\"formatted\":true")], names: [String] = []
        for size in [301.25, 327.5] {
            steps += [["op": "panel-size", "size": size], pause(100), toggle, pause(100)]
            for caret in [0, place] {
                let name = "\(size)-\(caret)"
                names.append(name)
                steps += [["op": "select", "range": [caret, 0]], ["op": "scroll-text", "range": [place, 0]], ["op": "scroll-by", "size": 5], pause(200),
                          toggle, pause(100), toggle, pause(100), row(name + "-0")]
                for _ in 0..<10 { steps += [toggle, toggle] }
                steps += [pause(100), row(name + "-10")]
            }
        }
        try launch(steps)
        for name in names {
            let before = try json(name + "-0.json"), after = try json(name + "-10.json")
            let y = try XCTUnwrap(before["scrollY"] as? Double)
            XCTAssertGreaterThan(y, 1000, name)
            XCTAssertEqual(after["top"] as? [Double], before["top"] as? [Double], name)
            XCTAssertEqual(try XCTUnwrap(after["scrollY"] as? Double), y, accuracy: 0.1, name)
        }
    }

    // Places inside a long block are in proportion; a closed <details> takes no place.
    func testScrollingInsideBlocks() throws {
        let code = (0..<400).map { "line \($0)" }.joined(separator: "\n")
        let hidden = "<details>\n<summary>closed</summary>\n\n" + (0..<50).map { "hidden \($0)\n\n" }.joined() + "</details>\n\n"
        let text = hidden + "```\n\(code)\n```\n\n" + (0..<100).map { "paragraph \($0)" }.joined(separator: "\n\n")
        // The line of the code at the top, from the height of the block.
        let line = """
        (() => { const r = document.querySelector('pre').getBoundingClientRect(); return Math.round(-r.top / r.height * 402) - 1 })()
        """
        let at = { (s: String) -> [String: Any] in ["op": "scroll-text", "range": [(text as NSString).range(of: s + "\n").location, 0]] }
        try launch([open(try file("a.md", text)), command("mode-split"), until("document.querySelectorAll('p').length", "150"),
                    at("line 200"), until("Math.abs(\(line) - 200) <= 1", "true"), at("line 390"), until("Math.abs(\(line) - 390) <= 1", "true"),
                    eval("scrollBy(0, document.querySelector('pre').getBoundingClientRect().top)", "x"), state("\"first\":\"```\"")])
    }

    // After an edit places still fit: at once, with the old page, and after its update.
    func testScrollingAfterAnEdit() throws {
        let text = longDocument(), new = String(repeating: "new line\n\n", count: 40)
        let after = new + text
        try launch([open(try file("a.md", text)), command("mode-split"), until("document.querySelectorAll('h2').length", "250"),
                    ["op": "type", "text": new], scrollSource(after, 90), onTop(90), until("document.querySelectorAll('p').length", "290"), onTop(90),
                    scrollPage(130), sourceShows(130),
                    ["op": "action", "name": "undo:"], until("document.querySelectorAll('p').length", "250"),
                    scrollSource(text, 40), onTop(40), scrollPage(41), sourceShows(41),
                    // An edit out of sight moves neither side.
                    eval("scrollY", "before"), ["op": "replace-in-place", "range": [0, 0], "text": "# Title\n\n"],
                    until("document.querySelectorAll('h1').length", "1"), onTop(41), sourceShows(41), md("s")])
        XCTAssertEqual(try json("s.md")["leader"] as? String, "Page")
    }

    // A long list goes to the page in several calls, and after the first one the page is shorter than before. An edit out of
    // sight does not move the reader, with synchronized scrolling and without it; a scroll between the calls counts.
    func testAnEditAboveInALongList() throws {
        let text = (0..<20_000).map { "- item \($0), one of the many items of this list\n" }.joined()
        let top = "[...document.querySelectorAll('li')].find((l) => l.getBoundingClientRect().bottom > 1).textContent.trim().split(',')[0]"
        let scroll = { (n: Int) in "scrollBy(0, document.querySelectorAll('li')[\(n)].getBoundingClientRect().top)" }
        let count = "document.querySelectorAll('li').length"
        // The reader scrolls as soon as the first call has made the page shorter. `early`: the page tells about it at once, before
        // the plugin knows that the call is over.
        let reader = { (early: Bool) in """
        (() => { new MutationObserver((_, o) => {
          if (\(count) < 20000) { o.disconnect(); window.shorter = \(count); \(scroll(3001)); if (\(early)) dispatchEvent(new Event('scroll')); }
        }).observe(document.querySelector('main'), { childList: true }); return 'on' })()
        """ }
        for (name, synced, scrolls, item) in [("synced", true, false, 15_000), ("apart", false, false, 15_000), ("reader", true, true, 3000),
                                              ("early", true, true, 3000)] {
            var steps = [open(try file(name + ".md", text)), command("mode-split"), until(count, "20000", timeout: 30),
                         ["op": "pluginSettings", "name": id, "text": "{\"sync_scroll\": \(synced)}"], pause(300),
                         eval(scroll(15_000), "x"), until(top, "item 15000"), state("\"place\":\"Line(15000")]
            if synced { steps.append(state("\"first\":\"- item 15000,")) }
            if scrolls { steps.append(eval(reader(name == "early"), "x")) }
            steps += [["op": "replace-in-place", "range": [(text as NSString).range(of: "- item 100,").location, 0], "text": "- new\n"],
                      until(count, "20001", timeout: 30), state("\"busy\":false"), pause(500),
                      eval(top, name + "-top"), eval("String(window.shorter)", name + "-shorter"), md(name)]
            try launch(steps)
            XCTAssertEqual(try value(name + "-top"), "\"item \(item)\"", name)
            XCTAssertEqual(try value(name + "-shorter") != "\"undefined\"", scrolls, name)
            if synced { XCTAssertEqual((try json(name + ".md")["first"] as? String)?.hasPrefix("- item \(item),"), true, name) }
        }
    }

    // Changes on both sides of the reader before the page is updated: "Replace All" is one edit from the first match to the
    // last one, and an insertion above comes together with one below. The reader stays at the same item, and with synchronized
    // scrolling so does the source, wherever the caret is.
    func testChangesAroundTheReaderInALongList() throws {
        let text = (0..<20_000).map { "- item \($0), one of the many items of this list\n" }.joined()
        let top = "[...document.querySelectorAll('li')].find((l) => l.getBoundingClientRect().bottom > 1).textContent.trim().split(',')[0]"
        let last = "[...document.querySelectorAll('li')].at(-1).textContent"
        let count = "document.querySelectorAll('li').length"
        let insert = { (n: Int) -> [String: Any] in
            ["op": "replace-in-place", "range": [(text as NSString).range(of: "- item \(n),").location, 0], "text": "- new\n"]
        }
        let replaceAll: [[String: Any]] = [["op": "action", "name": "replaceAllMatches:"], until(last, "the very very many", timeout: 30)]
        for synced in [false, true] {
            // The one below goes first: the place of the other one stays as it was.
            for (name, change) in [("all", replaceAll), ("two", [insert(19_000), insert(100), until(count, "20002", timeout: 30)])] {
                let n = "\(name)-\(synced)"
                var steps = [open(try file(n + ".md", text)), command("mode-split"), until(count, "20000", timeout: 30),
                             ["op": "pluginSettings", "name": id, "text": "{\"sync_scroll\": \(synced)}"],
                             ["op": "find", "path": "the many", "text": "the very very many"], pause(500),
                             ["op": "select", "range": [(text as NSString).range(of: "- item 3000,").location, 0]],
                             eval("scrollBy(0, document.querySelectorAll('li')[15000].getBoundingClientRect().top)", "x"),
                             until(top, "item 15000"), state("\"place\":\"Line(15000")]
                if synced { steps.append(state("\"first\":\"- item 15000,")) }
                steps += change + [state("\"busy\":false"), pause(500), eval(top, n + "-top"), md(n)]
                try launch(steps)
                let page = try value(n + "-top").trimmingCharacters(in: ["\""])
                XCTAssertEqual(page, "item 15000", n)
                if synced { XCTAssertEqual((try json(n + ".md")["first"] as? String)?.components(separatedBy: ",")[0], "- " + page, n) }
            }
        }
    }

    // FR-S2, 28: ⌘F as a real key press while the preview has the focus; the match comes to the visible part of the page.
    func testFindFromThePreview() throws {
        let text = longDocument()
        let visible = { (n: Int) in
            """
            (() => { const p = [...document.querySelectorAll('pre')].find(p => p.textContent.includes('needle\(n)\\n'));
              const r = p.getBoundingClientRect(); return r.top >= 0 && r.bottom <= innerHeight })()
            """
        }
        let keys = { (s: String) in s.map { ["op": "press", "name": String($0)] as [String: Any] } }
        try launch([open(try file("a.md", text)), command("mode-split"), until("document.querySelectorAll('h2').length", "250"),
                    command("focus-render"), ui("inside"), ["op": "press", "name": "cmd+f"], ui("find")]
                    + keys("needle200") + [["op": "press", "name": "return"], until(visible(200), "true"), ui("found"),
                    // The page is elsewhere, the source has the match on the screen and does not move.
                    ["op": "pluginSettings", "name": id, "text": "{\"sync_scroll\": false}"],
                    eval("scrollTo(0, 0)", "x"), ["op": "find", "path": "needle90"], ["op": "action", "name": "findNextMatch:"],
                    until(visible(90), "true")])
        XCTAssertTrue((try json("inside.ui")["focus"] as? String ?? "").contains("WKWebView"))
        XCTAssertFalse((try json("find.ui")["focus"] as? String ?? "WKWebView").contains("WKWebView"), "the search field has it")
        let selection = try XCTUnwrap(json("found.ui")["selection"] as? [Int])
        XCTAssertEqual((text as NSString).substring(with: NSRange(location: selection[0], length: selection[1])), "needle200")
        XCTAssertEqual(try json("found.ui")["text"] as? String, text)
    }

    // FR-S11, 29: the setting takes the sides apart at once and brings them together again.
    func testSynchronizedScrollingCanBeTurnedOff() throws {
        let text = longDocument()
        try launch([open(try file("a.md", text)), command("mode-split"), until("document.querySelectorAll('h2').length", "250"),
                    scrollSource(text, 50), onTop(50), eval("scrollY", "page-0"),
                    ["op": "pluginSettings", "name": id, "text": "{\"sync_scroll\": false}"],
                    scrollSource(text, 90), pause(500), eval("scrollY", "page-1"), ui("source-0"),
                    scrollPage(20), pause(500), ui("source-1"), eval(height(20), "height"),
                    ["op": "pluginSettings", "name": id, "text": "{\"sync_scroll\": true}"], onTop(90), scrollSource(text, 120), onTop(120)])
        XCTAssertEqual(try value("page-1"), try value("page-0"))
        XCTAssertEqual(try json("source-1.ui")["visibleRange"] as? [Int], try json("source-0.ui")["visibleRange"] as? [Int])
        XCTAssertEqual(try XCTUnwrap(Double(value("height"))), 0, accuracy: 0.01)
    }

    // The preview opens next to the visible part of the source, also after a restart, and follows what was scrolled without it.
    func testThePreviewOpensAtTheSource() throws {
        let text = longDocument(), a = try file("a.md", text)
        let steps = [open(a), command("mode-split"), until("document.querySelectorAll('h2').length", "250"), command("mode-source"),
                     scrollSource(text, 120), command("mode-split"), onTop(120), sourceShows(120)]
        try launch(steps)
        // The editor restores its scroll position, not the line: the page has to be where the source is.
        let section = "[...document.querySelectorAll('h2')].filter(h => h.getBoundingClientRect().top <= 1).length - 1"
        try launch([until("document.querySelectorAll('h2').length", "250"), until("scrollY > 0", "true"), placeRestored, pause(300), ui("s"), eval(section, "page")])
        let top = try XCTUnwrap(json("s.ui")["visibleRange"] as? [Int])[0]
        let source = (text as NSString).substring(to: top).components(separatedBy: "## Section").count - 2
        XCTAssertGreaterThan(source, 50)
        XCTAssertEqual(Double(try value("page")) ?? -1, Double(source), accuracy: 1)
    }

    // MARK: Images

    /// Images on the page: natural size → size on the page. And the frames instead of images.
    private let shown = "[...document.querySelectorAll('.pic img')].map(i => { const r = i.getBoundingClientRect(); return `${i.alt} ${i.naturalWidth}x${i.naturalHeight} ${Math.round(r.width)}x${Math.round(r.height)}` }).join()"
    private let frames = "[...document.querySelectorAll('.img')].map(f => [...f.children].map(c => c.textContent).join('|')).join()"

    // AC-S4, FR-S12, FR-S13, 35: paths from the folder of the file; what cannot be shown is a frame with the text and the path.
    func testLocalImages() throws {
        let folder = "Мои заметки/"
        _ = try png(folder + "img/a.png", 200, 100)
        _ = try png("b c.jpg", 60, 30)
        _ = try png(folder + "wide.png", 3000, 300)
        _ = try file(folder + "схема.svg", "<svg xmlns='http://www.w3.org/2000/svg' width='80' height='40'><rect width='80' height='40'/></svg>")
        _ = try file(folder + "text.png", "not an image")
        let pipe = path(folder + "pipe.png"), large = path(folder + "large.png")
        XCTAssertEqual(mkfifo(pipe, 0o600), 0)
        try png("", 10, 10).write(to: URL(fileURLWithPath: large))
        XCTAssertEqual(truncate(large, 50 * 1024 * 1024 + 1), 0)
        let text = """
        ![a](img/a.png) ![b](../b%20c.jpg) ![c](схема.svg) ![d](<\(path("b c.jpg"))>)

        ![wide](wide.png)

        <img alt="half" src="img/a.png" width="100"> <img alt="larger" src="img/a.png" width="900" height="900"> [![link](img/a.png)](https://a.example)

        ![none](img/none.png) ![zero](/dev/zero) ![pipe](pipe.png) ![large](large.png) ![folder](img) ![text](text.png) ![other](file:///a.png)
        """
        try launch([open(try file(folder + "a.md", text)), command("mode-split"), until("document.querySelectorAll('.pic img').length", "8"),
                    until("document.querySelectorAll('.img').length", "7"), eval(shown, "shown"), eval(frames, "frames"),
                    eval("document.documentElement.scrollWidth <= innerWidth", "fits"),
                    // Typing next to an image does not load it again.
                    eval("(globalThis.old = document.querySelector('.pic img'), 1)", "x"), ["op": "type", "text": "typed "],
                    until("document.body.textContent", "typed"), eval("document.querySelector('.pic img') === old", "same"),
                    ["op": "delete-file", "path": path(folder + "img/a.png")], command("refresh"),
                    until("document.querySelectorAll('.img').length", "11"), eval(frames, "deleted")])
        let images = try value("shown").trimmingCharacters(in: ["\""]).components(separatedBy: ",")
        for want in ["a 200x100 200x100", "b 60x30 60x30", "c 80x40 80x40", "d 60x30 60x30", "half 200x100 100x50", "larger 200x100 200x100",
                     "link 200x100 200x100"] {
            XCTAssertTrue(images.contains(want), "\(want) in \(images)")
        }
        XCTAssertTrue(images.contains { $0.hasPrefix("wide 3000x300") })
        XCTAssertEqual(try value("fits"), "true")
        XCTAssertEqual(try value("frames"),
                       "\"none|img/none.png,zero|/dev/zero,pipe|pipe.png,large|large.png,folder|img,text|text.png,other|file:///a.png\"")
        XCTAssertEqual(try value("same"), "true")
        XCTAssertTrue(try value("deleted").hasPrefix("\"a|img/a.png,"))
    }

    // AC-S5, FR-S14: a tab without a file asks to save it; then paths count from the folder of the file, wherever it is saved.
    func testImagesOfAnUnnamedTab() throws {
        _ = try png("img/a.png", 200, 100)
        try FileManager.default.createDirectory(atPath: path("other"), withIntermediateDirectories: true)
        try launch([["op": "new"], ["op": "attachPlugin", "name": id], command("mode-split"),
                    ["op": "type", "text": "![x](img/a.png) [y](a.md)"], until(frames, "x|Сохраните файл, чтобы увидеть картинку"),
                    eval("document.querySelector('a').click()", "x"), until("document.querySelector('#note')?.textContent", "Сохраните файл"),
                    ["op": "save-as", "path": path("a.md")], until(shown, "x 200x100"), md("saved"),
                    ["op": "save-as", "path": path("other/a.md")], until(frames, "x|img/a.png"),
                    ["op": "save-as", "path": path("b.md")], until(shown, "x 200x100")])
        XCTAssertEqual(try json("saved.md")["mode"] as? String, "split")
    }

    // AC-S6, NFR-4, 33: nothing goes to the web before "Load"; then all images of this tab are shown, and only of this one. The
    // permission outlives the web view, but not the tab: ⌘⇧T and a restart ask again.
    func testImagesFromTheWeb() throws {
        let server = try CountingServer(answer: png("", 200, 100)), secure = try CountingServer()
        let u = "http://127.0.0.1:\(server.port)", s = "https://127.0.0.1:\(secure.port)"
        let a = try file("a.md", "![one](\(u)/1.png)\n\n[![two](\(u)/2.png)](https://a.example)\n\n<img alt=three src=\"\(s)/3.png\">\n\nfile a")
        let b = try file("b.md", "![b](\(u)/b.png)\n\nfile b"), others = try (0..<4).map { try file("\($0).md", "file \($0)") }
        let count = "document.querySelectorAll('.img button').length"
        try launch([open(b), command("mode-split"), until(count, "1"), open(a), until(count, "3"), eval(frames, "frames"), pause(500),
                    ["op": "mark", "path": path("load")], eval("setTimeout(() => document.querySelectorAll('.img button')[1].click(), 50)", "x"),
                    until(shown, "one 200x100"), until(shown, "two 200x100"), until(frames, "three|"), eval(count, "left"), md("loaded")]
            // The web view of the tab is made again.
            + others.flatMap { [open($0), until("document.body.textContent", "file")] }
            + [["op": "select-tab", "index": 1], until(shown, "two 200x100"),
               ["op": "select-tab", "index": 0], until("document.body.textContent", "file b"), eval(count, "other tab"),
               ["op": "select-tab", "index": 1], until(shown, "one 200x100"), pause(300),
               ["op": "action", "name": "closeTab:"], pause(200), ["op": "mark", "path": path("closed")],
               ["op": "action", "name": "reopenClosedTab:"], until("document.body.textContent", "file a"), until(count, "3"), pause(500)])
        XCTAssertEqual(try value("frames"), "\"one|\(u)/1.png|Загрузить,two|\(u)/2.png|Загрузить,three|\(s)/3.png|Загрузить\"")
        XCTAssertEqual(try value("left"), "0")
        XCTAssertEqual(try json("loaded.md")["opened"] as? [String], [], "the button in a link is not the link")
        XCTAssertEqual(try value("other tab"), "1")
        try launch([until("document.body.textContent", "file a"), until(count, "3"), pause(500)])

        let times = server.times + secure.times
        let load = try XCTUnwrap(Double(String(contentsOfFile: path("load"), encoding: .utf8)))
        let closed = try XCTUnwrap(Double(String(contentsOfFile: path("closed"), encoding: .utf8)))
        XCTAssertGreaterThanOrEqual(server.stop(), 2)
        XCTAssertGreaterThan(secure.stop(), 0, "https is allowed too; nobody trusts this server, so there is no image")
        XCTAssertEqual(times.filter { $0 < load || $0 > closed }, [], "requests without the permission")
    }

    // FR-S11, 32: images that come later move neither side, whichever leads.
    func testScrollingTogetherWithImages() throws {
        let server = try CountingServer(answer: png("", 100, 300), delay: 0.02)
        for i in 0..<10 { _ = try png("img/\(i).png", 100, 150 + 40 * i) }
        let text = (0..<60).map { n in
            "## Section \(n)\n\n![local](img/\(n % 10).png)\n\ntext\n\n![web](http://127.0.0.1:\(server.port)/\(n).png)\n\n"
                + String(repeating: "word\n", count: 20) + "\n"
        }.joined()
        let a = try file("a.md", text)
        let loaded = { (n: Int) in self.until("document.querySelectorAll('.pic img').length", "\(n)", timeout: 30) }
        let top = { (n: Int) in "Math.round(\(self.heading(n)).getBoundingClientRect().top)" }
        // The source leads.
        try launch([open(a), command("mode-split"), until("document.querySelectorAll('h2').length", "60"), scrollSource(text, 40), onTop(40),
                    loaded(60), onTop(40), command("load-images"), onTop(40), loaded(120), pause(300), onTop(40), sourceShows(40), md("source"),
                    // The page leads: to a pixel, also when files are read again.
                    scrollPage(20), sourceShows(20), eval("(scrollBy(0, 30), scrollY)", "x"), pause(300), md("before"), eval(top(20), "top-0"),
                    ["op": "delete-file", "path": path("img/3.png")], command("refresh"),
                    until("document.querySelectorAll('.img').length", "6"), pause(300), eval(top(20), "top-1"), md("after")])
        XCTAssertEqual(try json("source.md")["leader"] as? String, "Source")
        XCTAssertEqual(try json("after.md")["leader"] as? String, "Page")
        for s in ["top-0", "top-1"] { XCTAssertEqual(try XCTUnwrap(Double(value(s))), -30, accuracy: 1, s) }
        XCTAssertEqual(try json("after.md")["first"] as? String, try json("before.md")["first"] as? String)
        // The page leads when "Load" is pressed.
        try launch([until("document.querySelectorAll('h2').length", "60"), loaded(54), scrollPage(30), sourceShows(30), command("load-images"),
                    loaded(114), pause(300), onTop(30), sourceShows(30)])
        _ = server.stop()
    }

    // 35: the tab goes away while its images are still being read or loaded.
    func testClosingATabWhileImagesLoad() throws {
        let server = try CountingServer(answer: png("", 100, 100), delay: 5)
        let noise = try png("", 2000, 2000, noise: true) // 16 MB
        try FileManager.default.createDirectory(atPath: path("img"), withIntermediateDirectories: true)
        for i in 0..<20 { try noise.write(to: root.appendingPathComponent("img/\(i).png")) }
        let local = (0..<20).map { "![](img/\($0).png)" }.joined(separator: "\n\n")
        let web = (0..<20).map { "![](http://127.0.0.1:\(server.port)/\($0).png)" }.joined(separator: "\n\n")
        let a = try file("a.md", "# local\n\n" + local), b = try file("b.md", "# web\n\n" + web)
        let close: [String: Any] = ["op": "action", "name": "closeTab:"]
        try launch([open(try file("c.md", "last")), command("mode-split"),
                    open(a), until("document.querySelectorAll('h1').length", "1"), close,
                    open(a), command("refresh"), command("refresh"), close,
                    open(b), until("document.querySelectorAll('.img button').length", "20"), command("load-images"),
                    until("document.querySelectorAll('h1').length", "1"), eval("document.querySelectorAll('.pic img, .img').length", "ready"), close,
                    open(a), until("document.querySelectorAll('h1').length", "1"), ["op": "disablePlugin", "name": id], pause(1000),
                    ["op": "enablePlugin", "name": id], close, until("document.body.textContent", "last"), ui("s")])
        XCTAssertEqual(try value("ready"), "0", "closed in the middle")
        XCTAssertEqual(try json("s.ui")["notifications"] as? [String], [])
        _ = server.stop()
    }

    // The page is made again while the images of the old one are still being read: they do not take the places of others.
    func testImagesReadForAPageThatIsGone() throws {
        for (name, width) in [("a", 10), ("b", 20), ("new", 30)] { _ = try png(name + ".png", width, 5) }
        let a = try file("a.md", "![a](a.png)\n\n![b](b.png)\n")
        try launch([command("test-hold-images"), open(a), command("mode-split"), state("\"held\":2"),
                    ["op": "select", "range": [0, 0]], ["op": "type", "text": "![new](new.png)\n\n"], state("\"held\":3"),
                    command("load-images"), state("\"held\":6"), eval(shown, "held"), command("test-release-images"),
                    until("document.querySelectorAll('.pic img').length", "3"), eval(shown, "shown")])
        XCTAssertEqual(try value("held"), "\"\"")
        XCTAssertEqual(try value("shown"), "\"new 30x5 30x5,a 10x5 10x5,b 20x5 20x5\"")
    }

    // MARK: Links and check boxes

    // AC-S8, FR-S15: every kind of link.
    func testLinks() throws {
        let text = longDocument()
        try FileManager.default.createDirectory(atPath: path("Tool.app/Contents"), withIntermediateDirectories: true)
        _ = try file("notes.txt", "x")
        let other = try file("другой.md", text)
        let links = ["https://a.example/x", "mailto:a@b.c", "Tool.app", "notes.txt", "javascript:alert(1)", "x-other:y", "none.md", "#none",
                     "#section-200", "%D0%B4%D1%80%D1%83%D0%B3%D0%BE%D0%B9.md#section-120", "другой.md#nothing", "a.md#section-30"]
        let a = try file("a.md", links.enumerated().map { "[l\($0.offset)](<\($0.element)>)" }.joined(separator: " ") + "\n\n" + text)
        let click = { (n: Int) in self.eval("[...document.querySelectorAll('a')].find(a => a.textContent === 'l\(n)')?.click()", "x") }
        let note = { (want: String) in self.until("document.querySelector('#note')?.textContent", want) }
        try launch([open(a), command("mode-split"), until("document.querySelectorAll('h2').length", "250")] + (0..<6).map(click)
            + [pause(300), md("opened"), ui("opened"), click(6), note("Файл не найден: none.md"), click(7), note("Раздел не найден: none"),
               click(8), sourceShows(200), onTop(200),
               // Opens a tab at the heading; the tab is there already the second time.
               click(9), sourceShows(120), until("document.querySelectorAll('a').length", "0"), onTop(120), ui("other"),
               ["op": "select-tab", "index": 0], until("document.querySelectorAll('a').length > 5", "true"), click(10), note("Раздел не найден: nothing"),
               ["op": "select-tab", "index": 0], until("document.querySelectorAll('a').length > 5", "true"), click(11), sourceShows(30), onTop(30),
               // Without the synchronized scrolling both sides go to the heading too.
               ["op": "pluginSettings", "name": id, "text": "{\"sync_scroll\": false}"], click(8), sourceShows(200), onTop(200),
               // The other tab shows only its source: the message is above the text.
               ["op": "select-tab", "index": 1], command("mode-source"), ["op": "select-tab", "index": 0],
               until("document.querySelectorAll('a').length > 5", "true"), click(10), uiUntil("toolbar", has: "nothing"), ui("above"),
               uiUntil("toolbar", hasNot: "nothing"), ui("later")])
        XCTAssertEqual(try json("opened.md")["opened"] as? [String],
                       ["https://a.example/x", "mailto:a@b.c", "reveal \(path("Tool.app"))", "reveal \(path("notes.txt"))"])
        XCTAssertEqual(try json("other.ui")["text"] as? String, try String(contentsOf: other, encoding: .utf8))
        let titles = { (s: String) in try XCTUnwrap(self.json(s + ".ui")["toolbar"] as? [[String: Any]]).compactMap { $0["title"] as? String } }
        XCTAssertEqual(try titles("above"), ["Исходник", "Сплит", "WYSIWYG", "Раздел не найден: nothing", "", "Схема"])
        XCTAssertEqual(try titles("later"), ["Исходник", "Сплит", "WYSIWYG", "", "Схема"])
    }

    // The heading of a link is forgotten if its file cannot be opened: later the file may be opened by hand.
    func testLinkToAFileThatCannotBeRead() throws {
        let locked = try file("b.md", longDocument())
        XCTAssertEqual(chmod(locked.path, 0), 0)
        try launch([open(try file("a.md", "[b](b.md#section-120)")), command("mode-split"), until("document.querySelectorAll('a').length", "1"),
                    eval("document.querySelector('a').click()", "x"), pause(500), md("after"), ui("after")])
        XCTAssertEqual(try json("after.md")["goal"] as? Bool, false)
        XCTAssertEqual(try json("after.ui")["text"] as? String, "[b](b.md#section-120)")
    }

    // IVZH-284: the number leads to the footnote and the arrow back to its first reference, `#name` to a heading with
    // `{#name}`. Both sides go. The definition stands in the middle of the document, and the text is not changed.
    func testFootnotesAndNamesOfHeadings() throws {
        let filler = { (from: Int) in (from..<from + 100).map { "## Section \($0)\n\ntext\n\n" }.joined() }
        let text = "[own](#привет)\n\n" + filler(0) + "first[^имя]\n\n" + filler(100) + "[^имя]: note\n\n    - [ ] task\n\n" + filler(200)
            + "second[^имя]\n\n## Named {#привет}\n\n" + filler(300)
        let a = try file("a.md", text)
        let near = { (js: String) in self.until("(r => r.top > -5 && r.top < innerHeight / 2)(\(js).getBoundingClientRect())", "true") }
        let references = "[...document.querySelectorAll('a')].filter(a => a.hash === '#fn:' + encodeURIComponent('имя'))"
        let back = "document.querySelector('a[data-back]')", named = "[...document.querySelectorAll('h2')].find(h => h.textContent === 'Named')"
        let click = { (js: String) in self.eval("\(js).click()", "x") }
        try launch([open(a), command("mode-split"), until("document.querySelectorAll('h2').length", "401"),
                    eval("\(references).map(a => a.textContent).join() + ' ' + document.querySelector('[data-note] sup').textContent", "numbers"),
                    eval("\(back).title + '|' + \(back).getAttribute('aria-label')", "label"),
                    click("\(references)[1]"), near("document.querySelector('[data-note]')"), state("\"first\":\"[^имя]: note\""),
                    click(back), near("\(references)[0]"), state("\"first\":\"first"),
                    click("document.querySelector('a')"), near(named), state("\"first\":\"## Named"), ui("read"),
                    scrollSource(text, 150), onTop(150), scrollSource(text, 250), onTop(250), scrollPage(220), sourceShows(220),
                    click("document.querySelector('[data-note] input')"), until("document.querySelector('[data-note] input').checked", "true"),
                    ui("checked")])
        XCTAssertEqual(try value("numbers"), "\"1,1 1\"")
        XCTAssertEqual(try value("label"), "\"Назад к тексту|Назад к тексту\"")
        XCTAssertEqual(try json("read.ui")["text"] as? String, text)
        XCTAssertEqual(try json("checked.ui")["text"] as? String, text.replacingOccurrences(of: "[ ]", with: "[x]"))
    }

    // FR-S7, 18, 34: a click in a CRLF file changes one character and nothing else; ⌘Z, pressed while the preview has the focus, takes it back.
    func testCheckBoxes() throws {
        let filler = (0..<100).map { "paragraph \($0)\n\n" }.joined()
        let list = "- [ ] первый 😀\n- [X] second\n\n> 1. * [ ] deep\n\n<zn-check at=\"0 3\"></zn-check> forged\n\n"
        // Three boxes: a tag of the author is not one.
        let text = (filler + list + filler).replacingOccurrences(of: "\n", with: "\r\n")
        let boxes = "[...document.querySelectorAll('input')]", states = boxes + ".map(b => Number(b.checked)).join('')"
        let click = { (n: Int) in self.eval("\(boxes)[\(n)].click()", "x") }
        let caret = (text as NSString).range(of: "paragraph 98").location
        try launch([open(try file("a.md", text)), command("mode-split"), until(states, "010"), ["op": "select", "range": [caret, 4]],
                    ["op": "scroll-text", "range": [(text as NSString).range(of: "- [ ]").location, 0]],
                    until("\(boxes)[0].getBoundingClientRect().top < 100", "true"), pause(300), command("focus-render"), ui("0"), eval("scrollY", "y0"),
                    click(0), until(states, "110"), ui("1"), eval("scrollY", "y1"),
                    ["op": "press", "name": "cmd+z"], until(states, "010"), ui("2"),
                    // Three at once: the page is older than the text for the last ones.
                    click(0), click(1), click(2), until(states, "101"), ui("3")])
        func changed(_ s: String) throws -> [String] {
            let new = try XCTUnwrap(json(s + ".ui")["text"] as? String)
            XCTAssertEqual(new.utf16.count, text.utf16.count)
            return zip(text.components(separatedBy: "\r\n"), new.components(separatedBy: "\r\n")).filter { $0 != $1 }.map(\.1)
        }
        XCTAssertEqual(try changed("1"), ["- [x] первый 😀"])
        XCTAssertEqual(try changed("2"), [])
        XCTAssertEqual(try changed("3"), ["- [x] первый 😀", "- [ ] second", "> 1. * [x] deep"])
        for s in ["0", "1"] {
            XCTAssertTrue((try json(s + ".ui")["focus"] as? String ?? "").contains("WKWebView"))
            XCTAssertEqual(try json(s + ".ui")["selection"] as? [Int], [caret, 4])
        }
        XCTAssertEqual(try json("1.ui")["visibleRange"] as? [Int], try json("0.ui")["visibleRange"] as? [Int])
        XCTAssertEqual(try value("y1"), try value("y0"))
        XCTAssertEqual(try json("2.ui")["canUndo"] as? Bool, false, "it was one step")
    }

    // 36: links, check boxes and "Load" with real key presses.
    func testKeyboardInThePreview() throws {
        let server = try CountingServer(answer: png("", 200, 100))
        let text = "[link](https://a.example)\n\n- [ ] item\n\n![web](http://127.0.0.1:\(server.port)/1.png)\n"
        let press = { (key: String) -> [String: Any] in ["op": "press", "name": key] }
        let active = { (want: String) in self.until("document.activeElement.localName", want) }
        try launch([open(try file("a.md", text)), command("mode-split"), until("document.querySelectorAll('button').length", "1"),
                    command("focus-render"), press("tab"), active("a"), press("return"), pause(200), md("link"),
                    press("tab"), active("input"), press("space"), until("document.querySelector('input').checked", "true"), active("input"),
                    press("space"), until("document.querySelector('input').checked", "false"),
                    press("tab"), active("button"), press("space"), until(shown, "web 200x100"), pause(200), ui("loaded"),
                    press("tab"), active("a")])
        XCTAssertEqual(try json("link.md")["opened"] as? [String], ["https://a.example"])
        XCTAssertEqual(try json("loaded.ui")["text"] as? String, text)
        XCTAssertTrue((try json("loaded.ui")["focus"] as? String ?? "").contains("WKWebView"), "the page was made again and has the keyboard")
        _ = server.stop()
    }

    // MARK: Failures

    // FR-S4, 17: the web process dies, the parser panics: a message, a button, and the button brings the page back.
    func testCrashAndParserPanic() throws {
        try launch([open(try file("a.md", "text")), command("mode-split"), until("document.body.textContent", "text"),
                    command("test-kill"), state("\"fail\":\"crashed\""), md("crashed"),
                    ["op": "type", "text": "edit "], pause(300), ui("editor"),
                    command("test-press", "refresh"), until("document.body.textContent", "edit text"), md("back"),
                    command("test-panic-parse"), ["op": "type", "text": "more "], state("\"fail\":\"parser\""), md("panic"),
                    command("refresh"), until("document.body.textContent", "edit more text"), md("again")])
        XCTAssertEqual(try json("crashed.md")["strip"] as? String, "Рендер неожиданно завершился.")
        XCTAssertEqual(try json("crashed.md")["refresh"] as? Bool, true)
        XCTAssertEqual(try json("editor.ui")["text"] as? String, "edit text")
        XCTAssertEqual(try json("back.md")["strip"] as? String, "")
        XCTAssertEqual(try json("panic.md")["strip"] as? String, "Не удалось показать документ.")
        XCTAssertEqual(try json("again.md")["strip"] as? String, "")
    }

    // 17, 24: a page that does not answer for 10 s is closed. In English.
    func testHungPage() throws {
        try launch([open(try file("a.md", "text")), command("mode-split"), until("document.body.textContent", "text"),
                    command("test-hang"), ["op": "type", "text": "edit "], ui("editor"), state("\"fail\":\"hung\"", timeout: 20), md("hung"), ui("ui"),
                    command("refresh"), until("document.body.textContent", "edit text")], env: ["ZNOTES_LANG": "en"])
        XCTAssertEqual(try json("editor.ui")["text"] as? String, "edit text")
        XCTAssertEqual(try json("hung.md")["strip"] as? String, "The preview is not responding.")
        let titles = try XCTUnwrap(json("ui.ui")["toolbar"] as? [[String: Any]]).compactMap { $0["title"] as? String }
        XCTAssertEqual(titles, ["Source", "Split", "WYSIWYG", "", "Diagram"])
        XCTAssertTrue("\(try XCTUnwrap(json("ui.ui")["menu"]))".contains("Refresh Preview"))
    }

    // 17: znotes itself stands still for 11 s, as when macOS holds its drawing. That is not the fault of the page: it stays.
    func testFreezeIsNotAHungPage() throws {
        try launch([open(try file("a.md", "text")), command("mode-split"), until("document.body.textContent", "text"),
                    command("test-freeze"), state("\"busy\":false"), md("after"),
                    ["op": "type", "text": "edit "], until("document.body.textContent", "edit text"), md("edited")])
        for name in ["after.md", "edited.md"] {
            XCTAssertEqual(try json(name)["fail"] as? String, "", name)
            XCTAssertEqual(try json(name)["pages"] as? Int, 1, name)
        }
    }

    // 19, NFR-6: a panic in a handler that WebKit calls turns the plugin off; znotes and the text live on.
    func testPanicInAHandler() throws {
        try launch([open(try file("a.md", "text")), command("mode-split"), until("document.body.textContent", "text"),
                    command("test-panic-handler"), pluginIsOff, ["op": "type", "text": "alive "], ui("s")])
        let s = try json("s.ui")
        let plugin = try XCTUnwrap((s["plugins"] as? [[String: Any]])?.first { $0["id"] as? String == id })
        XCTAssertEqual(plugin["loaded"] as? Bool, false)
        XCTAssertFalse(try XCTUnwrap(s["notifications"] as? [String]).isEmpty)
        XCTAssertEqual(s["text"] as? String, "alive text")
        XCTAssertEqual(try panel("s")["visible"] as? Bool, false)
    }

    // 17, NFR-6: the plugin goes away while the page and the worker still owe it answers, which then come to nobody.
    func testDisableDuringAnUpdate() throws {
        let big = String(repeating: "- item of a list\n", count: 225_000) // 3.8M
        try launch([open(try file("big.md", big)), command("mode-split"), pause(500), command("test-press", "refresh"),
                    state("\"busy\":true"), workerRuns, pause(900), md("busy"), ["op": "disablePlugin", "name": id]] + nobodyOwesAnswers + [ui("s")])
        XCTAssertEqual(try json("busy.md")["busy"] as? Bool, true, "disabled in the middle of the update")
        try checkGone(text: big)
    }

    func testDisableRightAfterTheSplit() throws {
        try launch([open(try file("a.md", "text")), command("mode-split"), ["op": "disablePlugin", "name": id]] + nobodyOwesAnswers + [ui("s")])
        try checkGone(text: "text")
    }

    func testPanicInACommandDuringAnUpdate() throws {
        let big = String(repeating: "- item of a list\n", count: 225_000)
        try launch([open(try file("big.md", big)), command("mode-split"), pause(500), command("test-press", "refresh"),
                    state("\"busy\":true"), workerRuns, pause(900), command("test-panic")] + nobodyOwesAnswers + [ui("s")])
        try checkGone(text: big)
        XCTAssertFalse(try XCTUnwrap(json("s.ui")["notifications"] as? [String]).isEmpty)
    }

    private func checkGone(text: String, line: UInt = #line) throws {
        let s = try json("s.ui")
        let plugin = try XCTUnwrap((s["plugins"] as? [[String: Any]])?.first { $0["id"] as? String == id }, line: line)
        XCTAssertEqual(plugin["loaded"] as? Bool, false, line: line)
        XCTAssertTrue(s["text"] as? String == text, "the text is intact", line: line)
        XCTAssertEqual(try panel("s")["visible"] as? Bool, false, line: line)
    }

    // 18: extreme nesting, also at the next launch.
    func testDeepNesting() throws {
        let deep = try file("deep.md", String(repeating: ">", count: 50_000) + " bottom\n\nafter")
        try launch([open(deep), command("mode-split"), until("document.body.textContent", "after", timeout: 30)])
        try launch([until("document.body.textContent", "bottom", timeout: 30), md("s")])
        XCTAssertEqual(try json("s.md")["fail"] as? String, "")
    }

    // 18: the same with tags the author wrote. Without the limit (nesting.rs) macOS 15 reads them longer than a page may be
    // silent. With 50 000 tags it is about 10 s, so a fast machine would be in time; the time grows as the square.
    func testDeepRawHTML() throws {
        let n = 150_000
        let divs = try file("divs.md", String(repeating: "<div>", count: n) + "bottom" + String(repeating: "</div>", count: n) + "\n\nafter")
        try launch([open(divs), command("mode-split"), until("document.body.textContent", "after", timeout: 30),
                    until("document.body.textContent", "bottom"), md("s")])
        XCTAssertEqual(try json("s.md")["fail"] as? String, "")
    }

    // 24, 25: the menu has every action, ⇧⌘M goes through the modes, "Stop" ends a long update.
    func testMenuShortcutAndStop() throws {
        let big = try file("big.md", String(repeating: "paragraph\n\n", count: 250_000)) // 2.75M, 250 000 blocks
        try launch([open(try file("a.md", "text")), ["op": "key", "name": "shift+cmd+m"], ui("split"), md("split"),
                    ["op": "key", "name": "shift+cmd+m"], md("wysiwyg"), ["op": "key", "name": "shift+cmd+m"], md("source"),
                    open(big), command("mode-split"), pause(200), command("refresh"), state("\"stop\":true"),
                    until("document.querySelectorAll('p').length > 0", "true", timeout: 30), command("stop"), state("\"busy\":false"), md("stopped")])
        XCTAssertEqual(try json("split.md")["mode"] as? String, "split")
        XCTAssertEqual(try json("wysiwyg.md")["mode"] as? String, "wysiwyg")
        XCTAssertEqual(try json("source.md")["mode"] as? String, "source")
        let titles = self.titles(try XCTUnwrap(json("split.ui")["menu"] as? [[String: Any]]))
        for t in ["Исходник", "Сплит", "WYSIWYG", "Открыть ссылку", "Следующий режим", "Обновить рендер", "Остановить обновление рендера", "Загрузить картинки", "Перейти в рендер"] {
            XCTAssertTrue(titles.contains(t), t)
        }
        let stopped = try json("stopped.md")
        XCTAssertEqual(stopped["strip"] as? String, "Показана часть документа.")
        XCTAssertGreaterThan(try XCTUnwrap(stopped["sections"] as? Int), 0)
        XCTAssertLessThan(try XCTUnwrap(stopped["sections"] as? Int), 250_000)
    }
}
