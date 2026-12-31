import XCTest

/// A click on a part of a diagram goes to its line, a link in it opens, and the line of an error is a link (IVZH-264).
final class MarkdownDiagramClickE2ETests: MarkdownTestCase {
    /// `Two` is in the middle, `One` above it, `Three` below it.
    private let code = "%%{init: {'theme': 'default'}}%%\ngraph TD\n  A[One]\n  B[Two]\n  C[Three]\n  A --> B\n  B --> C\n  click C \"https://example.com:8080/x?q=1\""
    private let first = "%%{init"
    private let link = "https://example.com:8080/x?q=1"
    /// Below the buttons, which stand on the top of a small picture.
    private let top = (0.5, 0.18), middle = (0.5, 0.5), bottom = (0.5, 0.93), corner = (0.01, 0.3)

    private func block(_ text: String, _ language: String = "mermaid") -> String { "```\(language)\n\(text)\n```\n" }
    private func inside(_ prefix: String, _ first: String, _ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            .map { $0.element.isEmpty ? "" : ($0.offset == 0 ? first : prefix) + $0.element }.joined(separator: "\n")
    }
    /// The same diagram wherever a block may stand.
    private var documents: [(name: String, text: String)] {
        let list = inside("  ", "- ", block(code)), both = "top\n\n" + inside("> ", "> ", list) + "\nend\n"
        return [("plain", "top\n\n" + block(code) + "\nend\n"),
                ("list", "top\n\n" + list + "\nend\n"),
                ("quote", "top\n\n" + inside("> ", "> ", block(code)) + "\nend\n"),
                ("both", both),
                ("crlf", ("top\n\n" + block(code) + "\nend\n").replacingOccurrences(of: "\n", with: "\r\n")),
                ("both-crlf", both.replacingOccurrences(of: "\n", with: "\r\n"))]
    }
    private func at(_ part: String, _ text: String) -> Int { (text as NSString).range(of: part).location }
    private func select(_ location: Int) -> [String: Any] { ["op": "select", "range": [location, 0]] }
    private func selection(_ name: String) throws -> Int { try XCTUnwrap(json(name + ".ui")["selection"] as? [Int])[0] }
    private var opened: String { "\"opened\":[\"\(link)\"]" }

    // MARK: The preview

    private let drawn = "document.querySelectorAll('.diagram img').length"
    private func click(_ at: (Double, Double)) -> [String: Any] {
        eval("""
        (() => { const i = document.querySelector('.diagram img'), r = i.getBoundingClientRect(), e = { bubbles: true, cancelable: true, clientX: r.left + r.width * \(at.0), clientY: r.top + r.height * \(at.1) }
          i.dispatchEvent(new MouseEvent('mousemove', e)); window.title_ = i.title; i.dispatchEvent(new MouseEvent('click', e)); return 1 })()
        """, "x")
    }

    // AC-D11: an element leads to its line, everything else to the first one, at any zoom and wherever the block is.
    func testElementsInThePreview() throws {
        var steps: [[String: Any]] = []
        for (name, text) in documents {
            steps += [open(try file(name + ".md", text)), command("mode-split"), until(drawn, "1", timeout: 30), select(0),
                      click(middle), pause(300), ui(name + "-two"), click(top), pause(300), ui(name + "-one"), click(corner), pause(300), ui(name + "-miss")]
        }
        steps += (0..<12).map { _ in command("diagram-in") }
        steps += [pause(300), eval("document.querySelector('.diagram .sheet').scrollLeft = 50, 1", "x"), click(middle), pause(300), ui("zoomed"),
                  eval("window.title_ === document.querySelector('.diagram').good.engine", "engine"), select(0),
                  click(bottom), state(opened), eval("window.title_", "title"), pause(200), ui("link"), md("link")]
        try launch(steps)
        for (name, text) in documents {
            XCTAssertEqual(try selection(name + "-two"), at("B[Two]", text), name)
            XCTAssertEqual(try selection(name + "-one"), at("A[One]", text), name)
            XCTAssertEqual(try selection(name + "-miss"), at(first, text), name)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name + ".md")), Data(text.utf8), name)
        }
        XCTAssertEqual(try selection("zoomed"), at("B[Two]", documents[documents.count - 1].text))
        XCTAssertEqual(try value("engine"), "true")
        XCTAssertTrue(try value("title").contains(link), "the address is seen before the click")
        XCTAssertEqual(try selection("link"), 0, "a link does not move the cursor")
    }

    // What is drawn over the line of a participant hides it: a note, and the words of a message to another one.
    func testANoteOverALine() throws {
        let code = "sequenceDiagram\n  participant Ann\n  participant Bob\n  participant Cid\n  Note over Bob: Checks the password\n  Ann->>Cid: straight through"
        let text = "top\n\n" + block(code) + "\nend\n"
        let places = [("note", (0.5, 0.365), "Note over"), ("line", (0.5, 0.457), "participant Bob"), ("words", (0.5, 0.505), "Ann->>Cid")]
        var steps = [["op": "window-grow", "size": 300], open(try file("a.md", text)), command("mode-split"), until(drawn, "1", timeout: 30)]
        for (name, place, _) in places { steps += [select(0), click(place), pause(300), ui("page-" + name)] }
        steps += [command("mode-wysiwyg"), formatted, select(at("end", text)), ready, pause(300)]
        for (name, place, _) in places { steps += [mouse("click", place), pause(300), ui("text-" + name), select(at("end", text)), pause(300)] }
        try launch(steps)
        for (name, _, line) in places {
            XCTAssertEqual(try selection("page-" + name), at(line, text), name)
            XCTAssertEqual(try selection("text-" + name), at(line, text), name)
        }
    }

    // The picture of an older text: its lines are not those of the text. A file of a diagram has no fence.
    func testLinesOfAnotherText() throws {
        let text = "top\n\n" + block(code), broken = at("A --> B", text)
        try launch([open(try file("a.md", text)), command("mode-split"), until(drawn, "1", timeout: 30), select(broken),
                    ["op": "type", "text": "\n]["], until("document.querySelectorAll('.diagram .bad .old').length", "1"), click(middle), pause(300), ui("old"),
                    open(try file("b.mmd", code)), command("mode-split"), until(drawn, "1", timeout: 30), click(middle), pause(300), ui("file"),
                    click(corner), pause(300), ui("miss")])
        XCTAssertEqual(try selection("old"), at(first, text))
        XCTAssertEqual(try selection("file"), at("B[Two]", code))
        XCTAssertEqual(try selection("miss"), 0)
    }

    // FR-D22: the number of the line in an error.
    func testTheLineOfAnErrorInThePreview() throws {
        let text = "top\n\n> " + "```plantuml\n> @startuml\n> A -> B\n> what is this\n> @enduml\n> ```\n"
        let button = "document.querySelector('.diagram .bad .line')"
        try launch([open(try file("a.md", text)), command("mode-split"), until("document.querySelectorAll('.diagram .bad .line').length", "1", timeout: 40),
                    eval("\(button).textContent + '|' + \(button).parentElement.textContent", "text"), eval("\(button).click(), 1", "x"), pause(300), ui("line")])
        let shown = try value("text")
        XCTAssertTrue(shown.contains("Строка 3 диаграммы|Строка 3 диаграммы: "), shown)
        XCTAssertEqual(try selection("line"), at("what is this", text))
    }

    // MARK: The formatted text

    private var formatted: [String: Any] { state("\"formatted\":true") }
    private var ready: [String: Any] { state("\"drawn\":1,", timeout: 40) }
    private func mouse(_ what: String, _ at: (Double, Double)? = nil, _ name: String = "x") -> [String: Any] {
        command("test-mouse", path(name + ".mouse") + "\n" + what + (at.map { " \($0.0) \($0.1)" } ?? ""))
    }
    private func menu(_ name: String) throws -> [String] {
        try String(contentsOf: root.appendingPathComponent(name + ".mouse"), encoding: .utf8).components(separatedBy: "\n")
    }

    // AC-D11, FR-D26: in the text, with the code closed and open above the picture. Esc leaves, the file stays as it was.
    func testElementsInTheFormattedText() throws {
        var steps: [[String: Any]] = [["op": "window-grow", "size": 300]]
        for (name, text) in documents {
            let end = at("end", text)
            steps += [open(try file(name + ".md", text)), command("mode-wysiwyg"), formatted, ready, pause(300),
                      mouse("click", middle), pause(300), ui(name + "-two"), select(end), pause(300),
                      mouse("click", corner), pause(300), ui(name + "-miss"),
                      // The code is there now, and the picture under it.
                      mouse("click", top), pause(200), ui(name + "-one"), mouse("click", corner), pause(200), ui(name + "-again"),
                      mouse("click", middle), pause(200), ["op": "command", "name": "cancelOperation:"], pause(300), ui(name + "-left"),
                      select(end), pause(200), ["op": "action", "name": "saveDocument:"], pause(200)]
        }
        try launch(steps)
        for (name, text) in documents {
            XCTAssertEqual(try selection(name + "-two"), at("B[Two]", text), name)
            XCTAssertEqual(try selection(name + "-miss"), at(first, text), name)
            XCTAssertEqual(try selection(name + "-one"), at("A[One]", text), name)
            XCTAssertEqual(try selection(name + "-again"), at(first, text), name)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name + ".md")), Data(text.utf8), name)
        }
    }

    // The map is where the picture is, at 400 % in a narrow window too.
    func testAZoomedDiagramInTheFormattedText() throws {
        var steps: [[String: Any]] = [["op": "window-grow", "size": 300], ["op": "window-width", "size": 480]]
        for (name, text) in documents {
            let end = at("end", text)
            steps += [open(try file(name + ".md", text)), command("mode-wysiwyg"), formatted, ready, select(at("A[One]", text))]
            steps += (0..<12).map { _ in command("diagram-in") }
            steps += [select(end), pause(500), ready, mouse("click", middle), pause(300), ui(name), md(name)]
        }
        try launch(steps)
        for (name, text) in documents {
            XCTAssertEqual(try selection(name), at("B[Two]", text), name)
            let diagram = try XCTUnwrap((try json(name + ".md")["diagrams"] as? [[String: Any]])?.first, name)
            XCTAssertEqual(try XCTUnwrap(diagram["zoom"] as? Double), 4, name)
        }
    }

    // AC-14 of Structurizr (IVZH-364): the address of an element opens, any other element leads to its line.
    func testAnAddressInStructurizr() throws {
        let code = "workspace {\n  model {\n    ann = person \"Ann\"\n    shop = softwareSystem \"Shop\" {\n      url \(link)\n    }\n    ann -> shop \"Buys\"\n  }\n}"
        let text = "top\n\n" + block(code, "structurizr") + "\nend\n"
        try launch([open(try file("a.md", text)), command("mode-split"), until(drawn, "1", timeout: 40), select(0),
                    click(top), pause(300), ui("ann"), md("before"), select(0), click((0.5, 0.88)), state(opened), eval("window.title_", "title"), pause(200), ui("shop")])
        XCTAssertEqual(try selection("ann"), at("ann = person", text))
        XCTAssertEqual(try json("before.md")["opened"] as? [String], [])
        XCTAssertEqual(try value("title"), "\"\(link)\"")
        XCTAssertEqual(try selection("shop"), 0)
    }

    // FR-D26: a link opens from the menu, and the code stays closed. A click goes to the line.
    func testALinkInTheFormattedText() throws {
        for (name, text) in documents where ["plain", "both"].contains(name) {
            try launch([["op": "window-grow", "size": 300], open(try file(name + ".md", text)), command("mode-wysiwyg"), formatted, ready, pause(300),
                        mouse("menu", middle, name + "-plain"), mouse("menu", bottom, name + "-link"), mouse("link", bottom), state(opened), pause(200),
                        ui(name + "-link"), mouse("click", bottom), pause(300), ui(name + "-click"), md(name + "-click")])
            XCTAssertEqual(try menu(name + "-plain").first, "Крупнее")
            XCTAssertEqual(try menu(name + "-link").first, "Открыть ссылку")
            XCTAssertEqual(Array(try menu(name + "-link").dropFirst()), try menu(name + "-plain"))
            XCTAssertEqual(try selection(name + "-link"), 0, name)
            XCTAssertEqual(try selection(name + "-click"), at("C[Three]", text), name)
            XCTAssertEqual(try json(name + "-click.md")["opened"] as? [String], [link], "a click opens no link here")
        }
    }

    func testTheLineOfAnErrorInTheFormattedText() throws {
        let bad = block("@startuml\nA -> B\nwhat is this\n@enduml", "plantuml")
        let texts = ["plain": bad, "quote": inside("> ", "> ", bad), "both": inside(">   ", "> - ", bad)].mapValues { "top\n\n" + $0 + "\nend\n" }
        var steps: [[String: Any]] = []
        for (name, text) in texts {
            steps += [open(try file(name + ".md", text)), command("mode-wysiwyg"), formatted, state("Строка 3", timeout: 40), pause(300),
                      mouse("line"), pause(300), ui(name)]
        }
        try launch(steps)
        for (name, text) in texts { XCTAssertEqual(try selection(name), at("what is this", text), name) }
    }

    // MARK: The large window

    private func large(_ want: String) -> [String: Any] {
        ["op": "pluginUntil", "name": "\(id)/test-large", "path": path("until-\(UUID().uuidString)"), "pattern": want, "timeout": 15]
    }
    private func largeClick(_ at: (Double, Double)) -> [String: Any] { command("test-large-click", "\(at.0) \(at.1)") }

    // The document has the same diagram twice: the click goes to the one that was opened, in both modes.
    func testTheLargeWindow() throws {
        let text = block(code) + "\nbetween\n\n" + block(code) + "\nend\n"
        let second = (text as NSString).range(of: "B[Two]", options: .backwards).location
        let openSecond = "document.querySelectorAll('.diagram')[1].querySelector('button[data-act=open]').click(), 1"
        let sharp = large("\"waiting\":false")
        try launch([open(try file("a.md", text)), command("mode-split"), until(drawn, "2", timeout: 30), eval(openSecond, "x"), sharp,
                    largeClick(middle), pause(500), ui("split"), largeClick((0.01, 0.01)), pause(500), ui("miss")]
                   + (0..<12).map { _ in command("test-large-key", "cmd =") }
                   + [sharp, largeClick(middle), pause(500), ui("zoomed"), command("test-large-key", "cmd 0"), sharp]
                   // The window is higher than the picture, and its third box is somewhere there.
                   + stride(from: 0.6, to: 0.9, by: 0.03).map { largeClick((0.5, $0)) }
                   + [state(String(opened.dropLast())),
                      command("test-large-key", "escape"), large("\"open\":false"),
                      command("mode-wysiwyg"), formatted, select(at("end", text)), select(second), command("diagram-open"), sharp,
                      select(0), largeClick(middle), pause(500), ui("text"), command("mode-source"), pause(500), largeClick(middle), pause(500), ui("source")])
        XCTAssertEqual(try selection("split"), second)
        XCTAssertEqual(try selection("miss"), (text as NSString).range(of: first, options: .backwards).location)
        XCTAssertEqual(try selection("zoomed"), second)
        XCTAssertEqual(try selection("text"), second)
        XCTAssertEqual(try selection("source"), at("B[Two]", text), "nobody knows which one")
    }

    // An image that is a diagram has its code in another file.
    func testAnImageHasNoMap() throws {
        _ = try file("x.mmd", code)
        try launch([open(try file("a.md", "top\n\n![](x.mmd)\n")), command("mode-split"), until(drawn, "1", timeout: 30), click(middle), click(bottom), pause(300), ui("page"),
                    eval("document.querySelector('.diagram button[data-act=open]').click(), 1", "x"), large("\"waiting\":false"),
                    largeClick(middle), largeClick(bottom), pause(300), ui("large"), md("large")])
        XCTAssertEqual(try selection("page"), 0)
        XCTAssertEqual(try selection("large"), 0)
        XCTAssertEqual(try json("large.md")["opened"] as? [String], [])
    }
}
