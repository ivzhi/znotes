import AppKit
import WebKit
import XCTest

/// What is done with a diagram of the preview (IVZH-259): zoom, the large window, a copy of the picture, a PNG or an SVG file.
final class MarkdownDiagramActionsE2ETests: MarkdownTestCase {
    private func block(_ text: String, _ language: String = "mermaid") -> String { "```\(language)\n\(text)\n```\n" }
    /// AC-D9: a sequence of 30 participants.
    private var wide: String { block("sequenceDiagram\n" + (0..<29).map { "  Participant\($0)->>Participant\($0 + 1): message \($0)" }.joined(separator: "\n")) }
    private let drawn = "document.querySelectorAll('.diagram img').length"
    private let width = "Math.round(document.querySelector('.diagram img').getBoundingClientRect().width)"

    private func press(_ act: String) -> String { "document.querySelector('.diagram button[data-act=\(act)]').click()" }
    private func key(_ key: String, meta: Bool = false, on selector: String = ".diagram .sheet") -> String {
        "document.querySelector('\(selector)').dispatchEvent(new KeyboardEvent('keydown', { key: '\(key)', metaKey: \(meta), bubbles: true, cancelable: true }))"
    }
    private func large(_ want: String) -> [String: Any] {
        ["op": "pluginUntil", "name": "\(id)/test-large", "path": path("until-\(UUID().uuidString)"), "pattern": want, "timeout": 10]
    }
    private func largeState(_ name: String) -> [String: Any] {
        ["op": "pluginUntil", "name": "\(id)/test-large", "path": path(name + ".large.json"), "pattern": ""]
    }
    /// Drawn and at rest.
    private var sharp: [String: Any] { large("\"waiting\":false") }
    private func largeKey(_ key: String) -> [String: Any] { command("test-large-key", key) }

    // AC-D9, FR-D17: larger and smaller up to 400 %, by the buttons and by the keys of a focused diagram.
    func testZoomOnThePage() throws {
        let fits = "document.querySelector('.diagram img').getBoundingClientRect().right <= innerWidth"
        let scrolls = "(s => s.scrollWidth > s.clientWidth && s.scrollHeight <= s.clientHeight + 1)(document.querySelector('.diagram .sheet'))"
        // The attribute is the size of the diagram; `naturalWidth` of an SVG follows what is shown.
        let natural = "document.querySelector('.diagram img').width / document.querySelector('.diagram img').getAttribute('width')"
        let labels = "[...document.querySelectorAll('.diagram button')].map(b => b.getAttribute('aria-label'))"
        let url = try file("a.md", wide)
        let before = try Data(contentsOf: url)
        try launch([open(url), command("mode-split"), until(drawn, "1", timeout: 20), eval(width, "fitted"), eval(fits, "fits"),
                    eval(labels, "labels"), eval("document.querySelector('.diagram .sheet').getAttribute('aria-label')", "name"),
                    eval("\(press("in")), 1", "x"), eval(width, "bigger"), eval(scrolls, "scrolls"),
                    eval("(\((0..<30).map { _ in press("in") }.joined(separator: ", ")), 1)", "x"), eval(natural, "largest"),
                    eval("\(press("fit")), 1", "x"), eval(width, "again"),
                    eval("\(key("=", meta: true))", "taken"), eval(width, "by-key"), eval("\(key("=", meta: false))", "plain"),
                    eval("\(key("0", meta: true)), 1", "x"), eval(width, "fit-by-key"),
                    command("diagram-in"), pause(500), eval(width, "by-command")])
        let fitted = try XCTUnwrap(Double(try value("fitted")))
        XCTAssertEqual(try value("fits"), "true")
        XCTAssertEqual(try value("labels"), #"["Крупнее","Мельче","Вписать","Открыть крупно","Копировать картинку","Сохранить PNG…","Сохранить SVG…"]"#)
        XCTAssertTrue(try value("name").contains("Диаграмма последовательности"))
        XCTAssertGreaterThan(try XCTUnwrap(Double(try value("bigger"))), fitted * 1.2)
        XCTAssertEqual(try value("scrolls"), "true", "the sheet scrolls to the side only")
        XCTAssertEqual(try XCTUnwrap(Double(try value("largest"))), 4, accuracy: 0.01)
        XCTAssertEqual(try value("again"), try value("fitted"))
        XCTAssertEqual(try value("taken"), "false", "the menu of the app must not get the key")
        XCTAssertEqual(try value("plain"), "true")
        XCTAssertGreaterThan(try XCTUnwrap(Double(try value("by-key"))), fitted * 1.2)
        XCTAssertEqual(try value("fit-by-key"), try value("fitted"))
        XCTAssertGreaterThan(try XCTUnwrap(Double(try value("by-command"))), fitted * 1.2)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    // A click on the picture puts the cursor into the code; a click on a button does not move it.
    func testAClickGoesToTheCode() throws {
        let text = "top\n\n> - item\n>\n>   ```mermaid\n>   graph TD; A-->B\n>   ```\n\nend\n"
        let code = (text as NSString).range(of: "graph TD").location
        try launch([open(try file("a.md", text)), command("mode-split"), until(drawn, "1", timeout: 20),
                    ["op": "select", "range": [1, 0]], eval("\(press("in")), 1", "x"), pause(300), ["op": "dump", "path": path("before")],
                    eval("document.querySelector('.diagram img').click(), 1", "x"), pause(500), ["op": "dump", "path": path("after")]])
        XCTAssertEqual(try caret("before"), 1)
        XCTAssertEqual(try caret("after"), code)
    }

    private func caret(_ name: String) throws -> Int {
        let dump = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(name))) as? [String: Any])
        let tabs = (dump["windows"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]]
        let selection = try XCTUnwrap(tabs?.first?["selection"] as? [Int], "\(dump)")
        return selection[0]
    }

    // AC-D9, AC-D21: Return opens the window; it zooms up to 400 %, has pixels only for what is seen, and Esc closes it.
    func testTheLargeWindow() throws {
        let many = (0..<30).map { _ in "cmd =" }
        try launch([open(try file("a.md", wide)), command("mode-split"), until(drawn, "1", timeout: 20),
                    eval("\(key("Enter")), 1", "x"), large("\"open\":true"), sharp, largeState("first")]
                   + many.map(largeKey) + [sharp, largeState("largest"), largeKey("cmd -"), largeKey("cmd 0"), sharp, largeState("fit"),
                    largeKey("escape"), large("\"open\":false"),
                    eval("\(press("open")), 1", "x"), large("\"open\":true"), largeKey("cmd w"), large("\"open\":false"),
                    command("diagram-open"), large("\"open\":true"), ["op": "dump", "path": path("tabs")]])
        let first = try json("first.large.json"), largest = try json("largest.large.json"), fit = try json("fit.large.json")
        XCTAssertTrue((first["title"] as? String ?? "").contains("Диаграмма последовательности"))
        let size = try XCTUnwrap(first["size"] as? [Double]), room = try XCTUnwrap(first["room"] as? [Double])
        XCTAssertLessThanOrEqual(try XCTUnwrap(first["zoom"] as? Double), 1)
        XCTAssertEqual(try XCTUnwrap(largest["zoom"] as? Double), 4)
        // Only a part has pixels.
        let area = try XCTUnwrap(largest["area"] as? [Double]), pixels = try XCTUnwrap(largest["pixels"] as? [Int])
        XCTAssertLessThan(area[2], size[0] / 2)
        XCTAssertLessThan(Double(pixels[0]), (room[0] + 300) * 3)
        XCTAssertGreaterThan(pixels[0], 0)
        XCTAssertEqual(fit["zoom"] as? Double, first["zoom"] as? Double)
        // All of it is seen when it fits.
        XCTAssertEqual(try XCTUnwrap(fit["area"] as? [Double])[2], size[0], accuracy: 1)
    }

    // AC-D22: in the dark theme a diagram without colors of its own is copied and saved light, twice as sharp.
    func testCopyAndSave() throws {
        let board = "dev.znotes.test.\(UUID().uuidString)", saved = path("saved.png")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(board))
        defer { pasteboard.releaseGlobally() }
        let url = try file("a.md", block("graph TD; A-->B"))
        let before = try Data(contentsOf: url)
        let note = "document.getElementById('note').textContent"
        try launch([open(url), command("mode-split"), ["op": "theme", "index": 2], until("matchMedia('(prefers-color-scheme: dark)').matches", "true"),
                    until(drawn, "1", timeout: 20), pause(500), eval("document.querySelector('.diagram img').getAttribute('width')", "natural"),
                    command("test-save-to", saved),
                    eval("\(press("copy")), 1", "x"), until(note, "Картинка скопирована"),
                    eval("\(press("save")), 1", "x"), until(note, "Картинка сохранена"), ["op": "theme", "index": 0]], env: ["ZNOTES_TEST_PASTEBOARD": board])
        let copied = try XCTUnwrap(pasteboard.data(forType: .png))
        XCTAssertEqual(copied, try Data(contentsOf: URL(fileURLWithPath: saved)))
        let image = try XCTUnwrap(NSBitmapImageRep(data: copied))
        let natural = try XCTUnwrap(Double(try value("natural").trimmingCharacters(in: ["\""])))
        XCTAssertEqual(Double(image.pixelsWide), natural * 2, accuracy: 2)
        let corner = try XCTUnwrap(image.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        XCTAssertEqual(corner.alphaComponent, 1)
        XCTAssertGreaterThan(corner.redComponent, 0.95)
        // The text is readable: there is something dark on the light background.
        let dark = (0..<image.pixelsWide).contains { x in
            stride(from: 0, to: image.pixelsHigh, by: 2).contains { (image.colorAt(x: x, y: $0)?.usingColorSpace(.sRGB)?.redComponent ?? 1) < 0.4 }
        }
        XCTAssertTrue(dark)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    // AC-D22, FR-D19: the SVG of a diagram without colors of its own is light too, has a background, and nothing in it runs or loads.
    // All diagrams of a block are in it. A browser shows it.
    func testSaveAnSvg() throws {
        let saved = path("saved.svg"), evil = "<script>alert(1)</script>"
        let text = block("@startuml\nA -> B : [[https://example.com/a first]]\n@enduml\n@startuml\nC -> D : \(evil) second\n@enduml", "plantuml")
        let url = try file("a.md", text), before = try Data(contentsOf: url)
        let note = "document.getElementById('note').textContent"
        try launch([open(url), command("mode-split"), ["op": "theme", "index": 2], until("matchMedia('(prefers-color-scheme: dark)').matches", "true"),
                    until(drawn, "1", timeout: 40), pause(500), eval("document.querySelector('.diagram img').getAttribute('width')", "natural"),
                    command("test-save-to", saved), eval("\(press("svg")), 1", "x"), until(note, "Картинка сохранена", timeout: 20), ["op": "theme", "index": 0]])
        let data = try Data(contentsOf: URL(fileURLWithPath: saved))
        let document = try XMLDocument(data: data), root = try XCTUnwrap(document.rootElement())
        let under = try XCTUnwrap(root.child(at: 0) as? XMLElement)
        XCTAssertEqual([under.name, under.attribute(forName: "fill")?.stringValue], ["rect", "#ffffff"])
        let elements = try document.nodes(forXPath: "//*").compactMap { $0 as? XMLElement }
        XCTAssertFalse(elements.contains { ["script", "a", "style", "foreignObject", "image"].contains($0.name ?? "") })
        for a in elements.flatMap({ $0.attributes ?? [] }) {
            XCTAssertFalse((a.name ?? "").hasPrefix("on") || (a.stringValue ?? "").contains("://"), "\(a)")
        }
        let words = root.stringValue ?? ""
        XCTAssertTrue(words.contains("first") && words.contains("second"), words)
        // As a browser opens it: a page of its own.
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 800))
        web.loadFileURL(URL(fileURLWithPath: saved), allowingReadAccessTo: URL(fileURLWithPath: saved).deletingLastPathComponent())
        let done = expectation(description: "the file is open")
        func look(_ left: Int) {
            web.evaluateJavaScript("document.readyState === 'complete' && document.documentElement.localName === 'svg' ? document.documentElement.getBoundingClientRect().width : 0") { width, _ in
                if let width = width as? Double, width > 0 {
                    XCTAssertEqual(String(Int(width.rounded())), try? self.value("natural").trimmingCharacters(in: ["\""]))
                    done.fulfill()
                } else if left > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { look(left - 1) }
                }
            }
        }
        look(100)
        wait(for: [done], timeout: 30)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    // A diagram larger than a picture can be: it opens, and the copy is smaller and says so.
    func testAHugeDiagram() throws {
        let board = "dev.znotes.test.\(UUID().uuidString)"
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(board))
        defer { pasteboard.releaseGlobally() }
        let huge = block("graph TD\n" + (0..<70).map { "  n\($0)[\"node number \($0) of a very long chain\"] --> n\($0 + 1)" }.joined(separator: "\n")
                         + "\n" + (0..<60).map { "  n0 --> side\($0)[another long name \($0)]" }.joined(separator: "\n"))
        let note = "document.getElementById('note').textContent"
        try launch([open(try file("a.md", huge)), command("mode-split"), until(drawn, "1", timeout: 30),
                    eval("\(press("open")), 1", "x"), large("\"open\":true"), sharp, largeState("open"),
                    largeKey("escape"), eval("\(press("copy")), 1", "x"), until(note, "уменьшенной", timeout: 20)],
                   env: ["ZNOTES_TEST_PASTEBOARD": board])
        let state = try json("open.large.json")
        let size = try XCTUnwrap(state["size"] as? [Double])
        XCTAssertGreaterThan(size[0] * size[1] * 4, 32e6, "the case is about a diagram above the limit")
        XCTAssertGreaterThan(try XCTUnwrap(state["pixels"] as? [Int])[0], 0)
        let image = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(pasteboard.data(forType: .png))))
        XCTAssertLessThanOrEqual(image.pixelsWide * image.pixelsHigh, 32_000_000)
    }

    func testACommandWithoutADiagram() throws {
        let note = "document.getElementById('note').textContent"
        try launch([open(try file("a.md", "# plain\n")), command("mode-split"), until("document.body.innerText", "plain"),
                    command("diagram-copy"), until(note, "Нет диаграммы"),
                    // There is a diagram at the cursor, but no picture of it.
                    open(try file("b.md", block("graph TD; A-->"))), command("mode-split"),
                    until("document.querySelectorAll('.diagram .bad').length", "1", timeout: 20), ["op": "select", "range": [12, 0]],
                    command("diagram-copy"), until(note, "ещё нет картинки")])
    }

    // A command of the menu is for the diagram with the keyboard only while the keyboard is on the page.
    func testACommandGoesWhereTheKeyboardIs() throws {
        let text = block("graph TD; A-->B") + "\n" + block("graph TD; C-->D")
        let second = (text as NSString).range(of: "C-->D").location
        let zoomed = "[...document.querySelectorAll('.diagram img')].map(i => i.style.width ? 1 : 0).join('')"
        let first = "document.querySelector('.diagram img').style.width"
        try launch([open(try file("a.md", text)), command("mode-split"), until(drawn, "2", timeout: 20),
                    command("focus-render"), eval("document.querySelector('.diagram .sheet').focus(), 1", "x"),
                    ["op": "select", "range": [second, 0]], command("diagram-in"), until(zoomed, "10"), eval(first, "before"),
                    // A click takes the keyboard to the text, and the element of the page stays active.
                    eval("document.querySelector('.diagram img').click(), 1", "x"), pause(500), ["op": "select", "range": [second, 0]],
                    command("diagram-in"), until(zoomed, "11"), eval(first, "after"),
                    eval("document.activeElement === document.querySelector('.diagram .sheet')", "active")])
        XCTAssertEqual(try value("after"), try value("before"))
        XCTAssertEqual(try value("active"), "true", "the case is about an element that stays active")
    }

    // The picture on the screen keeps its own text, however many times the text has changed while it was drawn.
    func testACopyIsOfThePictureOnTheScreen() throws {
        let board = "dev.znotes.test.\(UUID().uuidString)"
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(board))
        defer { pasteboard.releaseGlobally() }
        let text = block("graph TD; A-->B")
        let end = (text as NSString).range(of: "A-->B").upperBound
        // The answers wait until the test lets them in.
        let hold = "(window.real = zn.drawn, window.held = [], zn.drawn = (...a) => window.held.push(a), window.first = document.querySelector('.diagram img'), 1)"
        let held = "window.held.length"
        func answer(_ n: Int) -> [String: Any] { eval("(window.real(...window.held[\(n)]), 1)", "x") }
        try launch([open(try file("a.md", text)), command("mode-split"), until(drawn, "1", timeout: 20), eval(hold, "x"),
                    // A right text, then two wrong ones.
                    ["op": "select", "range": [end - 1, 1]], ["op": "type", "text": "C"], until(held, "1", timeout: 20),
                    ["op": "type", "text": "-->"], until(held, "2", timeout: 20),
                    ["op": "type", "text": "-->"], until(held, "3", timeout: 20),
                    answer(0), until("document.querySelector('.diagram img') !== window.first", "true"),
                    answer(1), answer(2), until("document.querySelectorAll('.diagram .bad').length", "1"),
                    eval("\(press("copy")), 1", "x"), until("document.getElementById('note').textContent", "Картинка скопирована", timeout: 20)],
                   env: ["ZNOTES_TEST_PASTEBOARD": board])
        XCTAssertNotNil(pasteboard.data(forType: .png))
    }

    // AC-D7 with AC-D9 and AC-D22: a diagram with a file that had to be allowed opens large and is copied.
    func testADiagramWithAnAllowedFile() throws {
        let board = "dev.znotes.test.\(UUID().uuidString)"
        let pasteboard = NSPasteboard(name: NSPasteboard.Name(board))
        defer { pasteboard.releaseGlobally() }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc"), withIntermediateDirectories: true)
        _ = try file("outside.puml", "class Outside")
        let note = "document.getElementById('note').textContent"
        try launch([open(try file("doc/a.md", block("!include ../outside.puml", "plantuml"))), command("mode-split"),
                    until("document.querySelectorAll('.diagram .bad button').length", "1", timeout: 40),
                    eval("document.querySelector('.diagram .bad button').click(), 1", "x"), until(drawn, "1", timeout: 40),
                    eval(width, "fitted"), eval("\(press("in")), 1", "x"), eval(width, "bigger"),
                    eval("\(press("open")), 1", "x"), large("\"open\":true"), sharp, largeKey("escape"), large("\"open\":false"),
                    eval("\(press("copy")), 1", "x"), until(note, "Картинка скопирована", timeout: 20)],
                   env: ["ZNOTES_TEST_PASTEBOARD": board])
        XCTAssertGreaterThan(try XCTUnwrap(Double(try value("bigger"))), try XCTUnwrap(Double(try value("fitted"))))
        XCTAssertNotNil(pasteboard.data(forType: .png))
    }

    // The large window draws itself anew in another theme, and does not come forward for that.
    func testAThemeDoesNotBringTheLargeWindowForward() throws {
        try launch([open(try file("a.md", block("graph TD; A-->B"))), command("mode-split"), until(drawn, "1", timeout: 20),
                    eval("\(press("open")), 1", "x"), large("\"open\":true"), sharp, largeState("light"),
                    ["op": "theme", "index": 2], large("\"back\":30,"), sharp, largeState("dark"),
                    largeKey("cmd w"), large("\"open\":false"), ["op": "theme", "index": 0], pause(1500), largeState("closed")])
        XCTAssertEqual(try json("light.large.json")["raised"] as? Int, 1)
        XCTAssertEqual(try json("dark.large.json")["raised"] as? Int, 1)
        XCTAssertEqual(try json("closed.large.json")["open"] as? Bool, false)
    }
}
