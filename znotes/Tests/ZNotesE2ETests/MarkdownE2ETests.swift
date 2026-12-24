import AppKit
import XCTest

/// End-to-end tests of the built-in Markdown plugin: the real app and the real web view.
/// Needs plugins/markdown/build.sh. The names in comments are criteria of the requirements (AC-…) and of the plan (numbers).
final class MarkdownE2ETests: XCTestCase {
    private var root: URL!
    private let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let id = "dev.znotes.markdown"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-markdown-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Attaching and modes

    // AC-C1, AC-C3, 10: which tabs get the buttons, the mode a file opens in, both also after a restart.
    func testButtonsAndTheModeOfNewFiles() throws {
        let files = try ["README.MD", "a.txt", "b.md", "c.markdown"].map { try file($0, "# x") }
        try launch([open(files[0]), ui("first"), md("first"),
                    ["op": "toolbarClick", "name": "split"], ui("clicked"),
                    ["op": "toolbarClick", "name": "split"], ui("again"),
                    open(files[1]), ui("txt"), ["op": "attachPlugin", "name": id], ui("txt-on"),
                    open(files[2]), md("second")])
        XCTAssertEqual(try toolbar("first"), ["source", "split"])
        XCTAssertEqual(try json("first.md")["mode"] as? String, "source", "nothing was chosen yet")
        XCTAssertEqual(try pressed("first"), ["source"])
        XCTAssertEqual(try pressed("clicked"), ["split"])
        XCTAssertEqual(try pressed("again"), ["split"], "a click on the current mode does not turn its button off")
        XCTAssertEqual(try toolbar("txt"), [])
        XCTAssertEqual(try toolbar("txt-on"), ["source", "split"])
        XCTAssertEqual(try json("second.md")["mode"] as? String, "split")

        try launch([pause(300), open(files[3]), md("third"), ["op": "select-tab", "index": 1], ui("txt-restart")])
        XCTAssertEqual(try json("third.md")["mode"] as? String, "split", "the choice outlives the app")
        XCTAssertEqual(try toolbar("txt-restart"), ["source", "split"])
    }

    // AC-C2: kill -9 keeps modes, the width of the panel and the carets.
    func testModesAndWidthSurviveKill9() throws {
        let a = try file("a.md", "# a\n\ntext"), b = try file("b.md", "# b\n\ntext")
        let steps = { (run: String) -> [[String: Any]] in
            [["op": "select-tab", "index": 0], self.ui(run + "-a"), self.md(run + "-a"),
             ["op": "select-tab", "index": 1], self.ui(run + "-b"), self.md(run + "-b")]
        }
        try launch([open(a), command("mode-split"), ["op": "panel-drag", "size": 310], ["op": "select", "range": [5, 2]],
                    open(b), command("mode-source"), ["op": "select", "range": [6, 0]], pause(2000)] + steps("before")
                    + [["op": "mark", "path": path("ready")], pause(60_000)], killWhen: "ready")
        try launch([pause(300)] + steps("after"))
        for run in ["before", "after"] {
            XCTAssertEqual(try json(run + "-a.md")["mode"] as? String, "split", run)
            XCTAssertEqual(try json(run + "-b.md")["mode"] as? String, "source", run)
            XCTAssertEqual(try XCTUnwrap(panel(run + "-a")["width"] as? Double), 310, accuracy: 1, run)
            XCTAssertEqual(try json(run + "-a.ui")["selection"] as? [Int], [5, 2], run)
            XCTAssertEqual(try json(run + "-b.ui")["selection"] as? [Int], [6, 0], run)
        }
    }

    // FR-C5: a closed tab comes back by ⌘⇧T with its mode, the width of its panel and the plugin enabled by hand.
    func testReopenedTabKeepsItsMode() throws {
        try launch([open(try file("other.md", "o")), open(try file("a.txt", "# a")), ["op": "attachPlugin", "name": id],
                    command("mode-split"), ["op": "panel-drag", "size": 310], pause(100), ui("before"),
                    ["op": "action", "name": "closeTab:"], pause(200), ui("closed"),
                    ["op": "action", "name": "reopenClosedTab:"], pause(300), ui("after"), md("after")])
        XCTAssertEqual(try toolbar("closed"), ["source", "split"], "the other tab")
        XCTAssertEqual(try panel("closed")["visible"] as? Bool, false)
        XCTAssertEqual(try json("after.md")["mode"] as? String, "split")
        XCTAssertEqual(try XCTUnwrap(panel("after")["width"] as? Double), try XCTUnwrap(panel("before")["width"] as? Double), accuracy: 1)
        XCTAssertEqual(try pressed("after"), ["split"])
    }

    // AC-C4: a round of modes changes no byte of any file and does not mark it as changed.
    func testModesDoNotChangeFiles() throws {
        let table = "| a | b\n|--|:-:|\n|  ragged| x | y |\n|broken\n"
        let text = "Heading\n=======\n\n# Title #  \n\n*a* _b_ **c** __d__\t\n\n\(table)\n<div>\n<b>html\n\n```\ncode  \n"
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
                      command("mode-next"), command("mode-next"), ui("\(i)"), command("mode-source"), ["op": "save"]]
        }
        try launch(steps)
        for (i, f) in files.enumerated() {
            let s = try json("\(i).ui")
            XCTAssertEqual(s["dirty"] as? Bool, false, f.0.lastPathComponent)
            XCTAssertEqual(s["canUndo"] as? Bool, false, f.0.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: f.0), f.1, f.0.lastPathComponent)
        }
    }

    // AC-C5: modes are not a part of the Undo history.
    func testUndoAfterAModeChange() throws {
        try launch([open(try file("a.md", "start ")), ["op": "select", "range": [6, 0]], ["op": "type", "text": "word"],
                    command("mode-next"), command("mode-next"), ["op": "action", "name": "undo:"], ui("s"), md("s")])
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
                    ["op": "type", "text": "new\n\n"], pause(400), md("typed"),
                    command("test-press", "refresh"), state("\"sections\":2", timeout: 40),
                    state("\"busy\":false", timeout: 40), md("shown"), until("document.querySelector('p').textContent", "new")])
        XCTAssertEqual(try json("opened.md")["mode"] as? String, "source", "though the last choice is the split")
        XCTAssertEqual(try json("opened.md")["last"] as? String, "split")
        XCTAssertEqual(try toolbar("opened"), ["source", "split", "big"])
        for s in ["split", "typed"] {
            let s = try json(s + ".md")
            XCTAssertEqual(s["sections"] as? Int, 0)
            XCTAssertEqual(s["refresh"] as? Bool, true)
            XCTAssertTrue((s["strip"] as? String ?? "").contains("больше 2 млн"), "\(s)")
        }
    }

    // 21: the split does not make keys slower as the text grows. Opening the panel once laid out the whole text, and TextKit
    // then moved every paragraph at each key: 90 ms here instead of 3.
    func testTypingInALongDocumentInTheSplit() throws {
        let long = try file("long.md", String(repeating: "- item of a list\n", count: 100_000)) // 1.7M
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
        XCTAssertEqual(try toolbar("5"), ["source", "split"], "enabled by hand stays with any name")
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
        XCTAssertEqual(try pressed("a").filter { ["source", "split"].contains($0) }, ["source"])
        XCTAssertEqual(try json("b.md")["mode"] as? String, "split")
    }

    // 9, NFR-3: restored tabs are not read from the disk by the plugin, and there is no web view without a split.
    func testRestoredTabsAreNotRead() throws {
        let files = try (0..<20).map { try file("\($0).md", "# \($0)") }
        try launch(files.map(open))
        try launch([pause(500), ui("s"), md("s")])
        XCTAssertEqual(try json("s.ui")["tabsReadFromDisk"] as? Int, 1)
        XCTAssertEqual(try json("s.md")["tabs"] as? Int, 20)
        XCTAssertEqual(try json("s.md")["pages"] as? Int, 0)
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
                    open(try file("a.md", text)), until("document.querySelectorAll('table').length", "1"), eval("""
                    (() => { const q = (s) => document.querySelectorAll(s).length;
                      return [q('h1'), q('h2'), q('ul ul ol'), q('del'), q('td[align=center] strong'), q('input:checked'),
                              q('input:not(:checked)'), q('input:not(:disabled)'), q('blockquote blockquote'), q('kbd'), q('.img')] })()
                    """, "counts"), eval("document.querySelector('pre').textContent", "yaml")])
        XCTAssertEqual(try value("counts"), "[1,1,1,1,1,1,1,0,1,1,1]")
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
        XCTAssertEqual(tags, ["a", "b", "code", "details", "div", "p", "span", "strong", "sub", "summary"])
        let attributes = Set(try value("attributes").trimmingCharacters(in: ["\""]).split(separator: " ").map(String.init))
        XCTAssertEqual(attributes.subtracting(["aria-label", "class", "data-l", "data-n", "data-open", "href", "open", "role"]), [])
        XCTAssertEqual(try value("title"), "\"\"")
        XCTAssertEqual(try value("last"), "\"after unclosed\"", "an unclosed tag ends with its block")
        XCTAssertEqual(try value("form"), "\"true,block\"")
        XCTAssertEqual(try json("s.md")["opened"] as? [String], [u + "/ping"], "only a click on a web link opens something")
        XCTAssertEqual(server.stop(), 0, "requests")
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
                          state("\"first\":\"\(line)\""), pause(300), eval("scrollY", n + "-y0"), eval("innerHeight", n + "-h0"),
                          grow, pause(700), md(n + "-high"), eval("innerHeight", n + "-h1"), eval("scrollY", n + "-y1"),
                          shrink, pause(700), md(n + "-low"), eval("scrollY", n + "-y2")]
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
                     scrollSource(text, 120), command("mode-split"), onTop(120), sourceShows(120), pause(1500)]
        try launch(steps)
        // The editor restores its scroll position, not the line: the page has to be where the source is.
        let section = "[...document.querySelectorAll('h2')].filter(h => h.getBoundingClientRect().top <= 1).length - 1"
        try launch([until("document.querySelectorAll('h2').length", "250"), until("scrollY > 0", "true"), pause(1000), ui("s"), eval(section, "page")])
        let top = try XCTUnwrap(json("s.ui")["visibleRange"] as? [Int])[0]
        let source = (text as NSString).substring(to: top).components(separatedBy: "## Section").count - 2
        XCTAssertGreaterThan(source, 50)
        XCTAssertEqual(Double(try value("page")) ?? -1, Double(source), accuracy: 1)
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
        XCTAssertEqual(titles, ["Source", "Split"])
        XCTAssertTrue("\(try XCTUnwrap(json("ui.ui")["menu"]))".contains("Refresh Preview"))
    }

    // 19, NFR-6: a panic in a handler that WebKit calls turns the plugin off; znotes and the text live on.
    func testPanicInAHandler() throws {
        try launch([open(try file("a.md", "text")), command("mode-split"), until("document.body.textContent", "text"),
                    command("test-panic-handler"), pause(500), ["op": "type", "text": "alive "], ui("s")])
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
                    state("\"busy\":true"), pause(900), md("busy"), ["op": "disablePlugin", "name": id], pause(11_000), ui("s")])
        XCTAssertEqual(try json("busy.md")["busy"] as? Bool, true, "disabled in the middle of the update")
        try checkGone(text: big)
    }

    func testDisableRightAfterTheSplit() throws {
        try launch([open(try file("a.md", "text")), command("mode-split"), ["op": "disablePlugin", "name": id], pause(11_000), ui("s")])
        try checkGone(text: "text")
    }

    func testPanicInACommandDuringAnUpdate() throws {
        let big = String(repeating: "- item of a list\n", count: 225_000)
        try launch([open(try file("big.md", big)), command("mode-split"), pause(500), command("test-press", "refresh"),
                    state("\"busy\":true"), pause(900), command("test-panic"), pause(11_000), ui("s")])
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

    // 24, 25: the menu has every action, ⇧⌘M goes through the modes, "Stop" ends a long update.
    func testMenuShortcutAndStop() throws {
        let big = try file("big.md", String(repeating: "paragraph\n\n", count: 250_000)) // 2.75M, 250 000 blocks
        try launch([open(try file("a.md", "text")), ["op": "key", "name": "shift+cmd+m"], ui("split"), md("split"),
                    ["op": "key", "name": "shift+cmd+m"], md("source"),
                    open(big), command("mode-split"), pause(200), command("refresh"), state("\"stop\":true"),
                    until("document.querySelectorAll('p').length > 0", "true", timeout: 30), command("stop"), state("\"busy\":false"), md("stopped")])
        XCTAssertEqual(try json("split.md")["mode"] as? String, "split")
        XCTAssertEqual(try json("source.md")["mode"] as? String, "source")
        let titles = self.titles(try XCTUnwrap(json("split.ui")["menu"] as? [[String: Any]]))
        for t in ["Исходник", "Сплит", "Следующий режим", "Обновить рендер", "Остановить обновление рендера", "Перейти в рендер"] {
            XCTAssertTrue(titles.contains(t), t)
        }
        let stopped = try json("stopped.md")
        XCTAssertEqual(stopped["strip"] as? String, "Показана часть документа.")
        XCTAssertGreaterThan(try XCTUnwrap(stopped["sections"] as? Int), 0)
        XCTAssertLessThan(try XCTUnwrap(stopped["sections"] as? Int), 250_000)
    }

    // MARK: Steps

    private func open(_ url: URL) -> [String: Any] { ["op": "open", "path": url.path] }
    private func pause(_ ms: Int) -> [String: Any] { ["op": "wait", "ms": ms] }
    /// What the user sees → `<name>.ui`; what the plugin knows → `<name>.md`.
    private func ui(_ name: String) -> [String: Any] { ["op": "pluginState", "path": path(name + ".ui")] }
    private func md(_ name: String) -> [String: Any] { command("test-state", path(name + ".md.json")) }

    private func command(_ name: String, _ argument: String? = nil) -> [String: Any] {
        var step: [String: Any] = ["op": "pluginCommand", "name": "\(id)/\(name)"]
        if let argument { step["text"] = argument }
        return step
    }

    /// Waits until the value of a JavaScript expression in the page contains `want`.
    private func until(_ js: String, _ want: String, timeout: Double = 10) -> [String: Any] {
        ["op": "pluginUntil", "name": "\(id)/test-eval", "path": path("until-\(UUID().uuidString)"), "text": js, "pattern": want, "timeout": timeout]
    }

    private func state(_ want: String, timeout: Double = 10) -> [String: Any] {
        ["op": "pluginUntil", "name": "\(id)/test-state", "path": path("until-\(UUID().uuidString)"), "pattern": want, "timeout": timeout]
    }

    /// The value of a JavaScript expression → `<name>.js`.
    private func eval(_ js: String, _ name: String) -> [String: Any] {
        ["op": "pluginUntil", "name": "\(id)/test-eval", "path": path(name + ".js"), "text": js, "pattern": ""]
    }

    // MARK: Results

    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func json(_ name: String) throws -> [String: Any] {
        let url = root.appendingPathComponent(name.hasSuffix(".md") ? name + ".json" : name)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any], name)
    }

    private func value(_ name: String) throws -> String { try String(contentsOf: root.appendingPathComponent(name + ".js"), encoding: .utf8) }
    private func panel(_ name: String) throws -> [String: Any] { try XCTUnwrap(json(name + ".ui")["panel"] as? [String: Any], name) }
    private func toolbar(_ name: String) throws -> [String] {
        try XCTUnwrap(json(name + ".ui")["toolbar"] as? [[String: Any]]).compactMap { $0["id"] as? String }
    }
    private func pressed(_ name: String) throws -> [String] {
        try XCTUnwrap(json(name + ".ui")["toolbar"] as? [[String: Any]]).filter { $0["on"] as? Bool == true }.compactMap { $0["id"] as? String }
    }
    private func titles(_ menu: [[String: Any]]) -> [String] {
        menu.flatMap { [$0["title"] as? String ?? ""] + titles($0["items"] as? [[String: Any]] ?? []) }
    }

    // MARK: App

    private func wait(for name: String) {
        let deadline = Date().addingTimeInterval(60)
        while !FileManager.default.fileExists(atPath: path(name)), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    }

    private func launch(_ steps: [[String: Any]], env extra: [String: String] = [:], killWhen: String? = nil,
                        file: StaticString = #filePath, line: UInt = #line) throws {
        let script = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps + [["op": "quit"]]).write(to: script)
        let log = root.appendingPathComponent("log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = path("support")
        env["ZNOTES_BUILTIN_PLUGINS_DIR"] = try dist().path
        env["ZNOTES_LANG"] = "ru"
        env["ZNOTES_TEST_SCRIPT"] = script.path
        p.environment = env.merging(extra) { $1 }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = try FileHandle(forWritingTo: log)
        try p.run()
        if let killWhen {
            wait(for: killWhen)
            kill(p.processIdentifier, SIGKILL)
            p.waitUntilExit()
            return
        }
        let deadline = Date().addingTimeInterval(90)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL); XCTFail("app did not quit", file: file, line: line) }
        let why = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").filter { $0.contains("znotes") }.suffix(4).joined(separator: "\n") ?? ""
        XCTAssertEqual(p.terminationReason, .exit, why, file: file, line: line)
        XCTAssertEqual(p.terminationStatus, 0, "a wait step timed out: \(why)", file: file, line: line)
    }

    private func dist() throws -> URL {
        let dist = packageRoot.appendingPathComponent("plugins/markdown/dist")
        guard FileManager.default.fileExists(atPath: dist.appendingPathComponent("\(id)/plugin.json").path) else {
            if ProcessInfo.processInfo.environment["ZNOTES_RUST_REQUIRED"] == "1" { XCTFail("the Markdown plugin is not built") }
            throw XCTSkip("the Markdown plugin is not built (plugins/markdown/build.sh)")
        }
        return dist
    }

    private func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }

    /// The C fixture with two panels in every tab.
    private func cFixture() throws -> URL {
        let folder = root.appendingPathComponent("fixture-plugin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["clang", "-dynamiclib", "-arch", "arm64", "-O1", "-DFIX_PANELS",
                       "-I", packageRoot.appendingPathComponent("Sources/ZNotesPluginABI/include").path,
                       packageRoot.appendingPathComponent("Tests/Fixtures/ZNTestPluginC/fixture.c").path,
                       "-o", folder.appendingPathComponent("libfixture.dylib").path]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        _ = try file("fixture-plugin/plugin.json", """
        {"id": "dev.znotes.fixture", "name": "Fixture", "version": "1.0.0", "api_version": 1, "library": "libfixture.dylib",
         "permissions": ["editor.read", "editor.write", "ui"], "activation": "global"}
        """)
        return folder
    }
}

/// Counts connections to a local port.
private final class CountingServer {
    let port: UInt16
    private let socket: Int32
    private var count = 0
    private let done = DispatchSemaphore(value: 0)

    init() throws {
        socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let s = socket
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, size) == 0 && listen(s, 64) == 0 && getsockname(s, $0, &size) == 0 }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(socket, nil, nil)
                if c < 0 { break }
                count += 1
                close(c)
            }
            done.signal()
        }
    }

    func stop() -> Int {
        shutdown(socket, SHUT_RDWR)
        close(socket)
        _ = done.wait(timeout: .now() + 2)
        return count
    }
}
