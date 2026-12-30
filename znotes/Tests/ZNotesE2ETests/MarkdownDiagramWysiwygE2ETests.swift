import AppKit
import XCTest

/// Diagrams in the text of the WYSIWYG mode (IVZH-261): the picture in place of the code, the way in and out, errors, actions.
final class MarkdownDiagramWysiwygE2ETests: MarkdownTestCase {
    private func block(_ text: String, _ language: String = "mermaid") -> String { "```\(language)\n\(text)\n```\n" }
    private let small = "graph TD\n  A-->B"
    private func select(_ location: Int, _ length: Int = 0) -> [String: Any] { ["op": "select", "range": [location, length]] }
    private func key(_ name: String) -> [String: Any] { ["op": "command", "name": name + ":"] }
    private func action(_ name: String) -> [String: Any] { ["op": "action", "name": name + ":"] }
    private func type(_ text: String) -> [String: Any] { ["op": "type", "text": text] }
    private func at(_ part: String, _ text: String) -> Int { (text as NSString).range(of: part).location }
    private var formatted: [String: Any] { state("\"formatted\":true") }
    /// The first diagram has its picture and pixels.
    private var drawn: [String: Any] { drawn(1) }
    private func drawn(_ count: Int) -> [String: Any] { state("\"drawn\":\(count),", timeout: 40) }
    private func diagrams(_ name: String) throws -> [[String: Any]] { try XCTUnwrap(json(name + ".md")["diagrams"] as? [[String: Any]]) }
    private func diagram(_ name: String) throws -> [String: Any] { try XCTUnwrap(diagrams(name).first, name) }
    private func texts(_ name: String) throws -> [String] { try XCTUnwrap(diagram(name)["texts"] as? [String]) }
    private func selection(_ name: String) throws -> [Int] { try XCTUnwrap(json(name + ".ui")["selection"] as? [Int]) }
    private func text(_ name: String) throws -> String { try XCTUnwrap(json(name + ".ui")["text"] as? String) }
    private func shown(_ name: String) throws -> String { try XCTUnwrap(json(name + ".ui")["shownText"] as? String) }
    private func snapshot(_ name: String) -> [String: Any] { ["op": "snapshot", "path": path(name + ".png")] }

    private func view(_ name: String) -> [String: Any] { ["op": "view-state", "path": path(name + ".view")] }
    private func press(_ n: Int) -> [String: Any] { command("test-press-diagram", "\(n)") }
    private func click(_ location: Int) -> [String: Any] { ["op": "click", "range": [location, 0]] }
    private let c4 = "@startuml\n!include <C4/C4_Context>\nPerson(u, \"User\")\nSystem(s, \"System\")\nRel(u, s, \"Uses\")\n@enduml"
    /// Every diagram that has been on the screen has its picture, and those there have their pixels.
    private func isVisible(_ d: [String: Any]) -> Bool { d["visible"] as? Bool == true }

    /// The lines on the screen: their numbers from 0 and their places in the document.
    private func places(_ name: String) throws -> [Int: Double] {
        var places: [Int: Double] = [:]
        for line in try XCTUnwrap(json(name)["text"] as? [[Double]]) { places[Int(line[0])] = line[1] }
        return places
    }

    // AC-D1, FR-D14, FR-D25: the picture is in place of the code, a click opens the code, and the picture is back after that.
    func testThePictureIsInPlaceOfTheCode() throws { try checkThePictureIsInPlaceOfTheCode(grow: 300) }

    /// The screen of the machines of GitHub has no room for a high window.
    func testThePictureIsInPlaceOfTheCodeInALowWindow() throws { try checkThePictureIsInPlaceOfTheCode(grow: -60) }

    private func checkThePictureIsInPlaceOfTheCode(grow: Int) throws {
        let text = "# Title\n\nabove\n\n" + block("sequenceDiagram\n  Alice->>Bob: Hello") + "\nbetween\n\n" + block(c4, "plantuml") + "\nend\n"
        let url = try file("a.md", text)
        let fence = at("```mermaid", text)
        try launch([["op": "window-grow", "size": grow], open(url), command("mode-wysiwyg"), formatted,
                    drawn(2), pause(1000), md("0"), ui("0"), ["op": "top-state", "path": path("0.top")],
                    select(at("above", text)), view("0"), click(fence), pause(300), ui("open"), md("open"), view("open"),
                    select(at("between", text)), pause(300), ui("back"), md("back"), ["op": "top-state", "path": path("back.top")],
                    action("saveDocument"), pause(300)])
        let both = try diagrams("0")
        XCTAssertEqual(both.map { $0["label"] as? String }, ["Диаграмма последовательности", "Диаграмма C4"])
        for d in both {
            XCTAssertTrue(isVisible(d))
            XCTAssertEqual(d["texts"] as? [String], [])
            XCTAssertGreaterThan(try XCTUnwrap(d["pixels"] as? [Int])[0], 0)
        }
        // The end is on the screen only if that is high enough.
        let seen = try shown("0"), start = "# Title\n\nabove\n\n\nbetween\n"
        XCTAssertTrue(seen.hasPrefix(start) && (start + "\n\nend\n").hasPrefix(seen), seen)
        XCTAssertEqual(try selection("open"), [at("sequenceDiagram", text), 0])
        XCTAssertTrue(try shown("open").contains(block("sequenceDiagram\n  Alice->>Bob: Hello")))
        XCTAssertEqual(try json("open.ui")["focus"] as? String, "ZTextView")
        XCTAssertEqual(try diagrams("open").first.map(isVisible), true, "it stands under the code")
        XCTAssertEqual(try json("open.view")["scrollY"] as? Double, try json("0.view")["scrollY"] as? Double, "the text above stays")
        // A low window scrolls to keep the line with the caret, so the first lines may be out of it, and the last one in it.
        let again = try shown("back")
        XCTAssertTrue(again.contains("\nbetween\n"), again)
        for code in ["```", "Alice", "@startuml"] { XCTAssertFalse(again.contains(code), again) }
        // The lines are where they were in the document.
        let old = try places("0.top"), new = try places("back.top")
        let common = old.keys.filter { new[$0] != nil }.sorted()
        let between = text.components(separatedBy: "\n").firstIndex(of: "between") ?? -1
        XCTAssertTrue(common.contains(between) && common.count > 3, "\(common)")
        for line in common { XCTAssertEqual(try XCTUnwrap(old[line]), try XCTUnwrap(new[line]), accuracy: 1, "line \(line)") }
        XCTAssertEqual(try diagrams("back").map(isVisible), [true, true])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    // AC-D4: only the lines that the user has changed are other lines, with every line break.
    func testOnlyTheEditedLinesChange() throws {
        for (name, eol) in [("lf", "\n"), ("crlf", "\r\n")] {
            let text = ("x\n\n" + block("sequenceDiagram\n  Alice->>Bob: Hello\n  Bob-->>Alice: Hi") + "\nend\n").replacingOccurrences(of: "\n", with: eol)
            let url = try file(name + ".md", text)
            try launch([open(url), command("mode-wysiwyg"), formatted, drawn, md("0"), click(at("```mermaid", text)), pause(200),
                        select(at("Bob: Hello", text), 3), type("Robert"), formatted, select(0), drawn, pause(300), md("1"), ui("1"),
                        action("saveDocument"), pause(300)])
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text.replacingOccurrences(of: "Bob: Hello", with: "Robert: Hello"), name)
            XCTAssertNotEqual(try diagram("0")["size"] as? [Double], try diagram("1")["size"] as? [Double], "drawn anew, \(name)")
            XCTAssertEqual(try diagram("0")["id"] as? Int, try diagram("1")["id"] as? Int, "the same view, \(name)")
            XCTAssertFalse(try shown("1").contains("Robert"))
        }
    }

    // AC-D15: the arrows go into the code from both sides and out of it. The row of the caret is always on the screen.
    func testArrows() throws {
        let code = "sequenceDiagram\n  Alice->>Bob: Hello\n  Bob-->>Alice: Hi"
        let filler = (0..<12).map { "line \($0)" }.joined(separator: "\n")
        let text = filler + "\nabove\n" + block(code) + "below\n" + filler
        let start = at("```mermaid", text), end = at("```\nbelow", text) + 3, lines = 5
        var steps: [[String: Any]] = [open(try file("a.md", text)), ["op": "scroll-text", "range": [at("line 9", text), 0]], command("mode-wysiwyg"), formatted, drawn, pause(500)]
        steps += [select(at("above", text) + 3), key("moveDown"), pause(200), ui("in"), view("in")]
        steps += (0..<lines).flatMap { i in [key("moveDown"), pause(100), view("down-\(i)")] } + [ui("out"), md("out")]
        steps += [key("moveUp"), pause(200), ui("in-up"), view("in-up")]
        steps += (0..<lines).flatMap { i in [key("moveUp"), pause(100), view("up-\(i)")] } + [ui("out-up")]
        steps += [select(at("below", text)), key("moveLeft"), pause(100), ui("left"), select(start - 1), key("moveRight"), pause(100), ui("right")]
        try launch(steps)
        XCTAssertEqual(try selection("in"), [start, 0], "not at the far end")
        XCTAssertEqual(try selection("in-up"), [end, 0])
        XCTAssertEqual(try selection("left"), [end, 0])
        XCTAssertEqual(try selection("right"), [start, 0])
        XCTAssertGreaterThanOrEqual(try selection("out")[0], at("below", text))
        XCTAssertLessThan(try selection("out-up")[0], start)
        XCTAssertTrue(isVisible(try diagram("out")))
        for name in ["in", "in-up"] + (0..<lines).flatMap({ ["down-\($0)", "up-\($0)"] }) {
            XCTAssertEqual(try json(name + ".view")["caretVisible"] as? Bool, true, name)
        }
    }

    // AC-D15: a file that starts and ends with a diagram.
    func testArrowsAtTheEdgesOfAFile() throws {
        let one = "```mermaid\n\(small)\n```", text = "\(one)\nmiddle\n\(one)", last = (text as NSString).length
        try launch([open(try file("a.md", text)), command("mode-wysiwyg"), formatted, select(at("middle", text) + 2), drawn(2), pause(500), md("0"), ui("0"),
                    key("moveDown"), pause(100), ui("down"), key("moveToEndOfDocument"), pause(100), ui("end"), view("end"),
                    key("moveUp"), key("moveUp"), key("moveUp"), key("moveUp"), pause(100), ui("left"), md("left"),
                    key("moveUp"), pause(100), ui("first"), key("moveToBeginningOfDocument"), pause(100), ui("start"),
                    select(at("middle", text)), key("moveToBeginningOfDocument"), pause(100), ui("top")])
        XCTAssertEqual(try shown("0"), "middle\n")
        XCTAssertEqual(try selection("down"), [at("middle", text) + 7, 0])
        XCTAssertEqual(try selection("end"), [last, 0])
        XCTAssertEqual(try json("end.view")["caretVisible"] as? Bool, true)
        XCTAssertEqual(try diagrams("left").map(isVisible), [true, true])
        XCTAssertEqual((text as NSString).lineRange(for: NSRange(location: try selection("left")[0], length: 0)).location, at("middle", text))
        XCTAssertEqual(try selection("first"), [(one as NSString).length, 0])
        XCTAssertEqual(try selection("start"), [0, 0])
        XCTAssertEqual(try selection("top"), [0, 0])
    }

    // FR-D11, FR-D22: the last good picture with the reason above it, or the reason and the code. No picture is needed to edit.
    func testErrors() throws {
        let text = "x\n\n" + block(small) + "\n" + block("graph TD\n  A[") + "\nend\n"
        let arrow = at("-->", text)
        try launch([open(try file("a.md", text)), command("mode-wysiwyg"), formatted, drawn, state("Mermaid", timeout: 20), pause(500), md("0"),
                    click(at("```mermaid", text)), pause(200), select(arrow, 3), type("--"), formatted, select(0), state("последний верный", timeout: 20), pause(500), md("bad"),
                    select(arrow, 2), type("---"), formatted, select(0), pause(1500), md("mended")])
        let two = try diagrams("0")
        XCTAssertEqual(two[1]["picture"] as? Bool, false)
        let words = try XCTUnwrap(two[1]["texts"] as? [String])
        XCTAssertTrue(words[0].hasPrefix("Строка "), "\(words)")
        XCTAssertTrue(words[1].hasPrefix("Mermaid "), "\(words)")
        XCTAssertEqual(words[2], "code: graph TD\n  A[")
        let bad = try texts("bad")
        XCTAssertEqual(bad.count, 3, "\(bad)")
        XCTAssertEqual(try diagram("bad")["picture"] as? Bool, true)
        XCTAssertFalse(bad.contains { $0.hasPrefix("code: ") })
        XCTAssertEqual(try texts("mended"), [])
    }

    // FR-D2, FR-D3, FR-D11, FR-D19: `::: mermaid` and a block with two diagrams, an error in the second one, and both in a file.
    func testOtherNamesAndSeveralDiagrams() throws {
        let one = "@startuml\nBob -> Alice : one\n@enduml\n", two = "@startuml\nBob -> Alice : two\n@enduml"
        let text = "x\n\n" + block(one + two, "uml") + "\n::: mermaid\n\(small)\n:::\n\nend\n", saved = path("saved.svg")
        let end = at(": two", text) + 5, url = try file("a.md", text)
        try launch([["op": "window-grow", "size": 300], open(url), command("mode-wysiwyg"), formatted, drawn(2), pause(500), md("0"), ui("0"),
                    click(at("::: mermaid", text)), pause(300), ui("open"), select(0), pause(200),
                    command("test-save-to", saved), command("diagram-svg"), uiUntil("toolbar", has: "Картинка сохранена"),
                    click(at("```uml", text)), pause(200), select(end), type("\nfoo bar"), formatted, state("последний верный", timeout: 20), pause(300), md("live"),
                    escape, pause(300), md("bad"), ui("bad")])
        let both = try diagrams("0")
        XCTAssertEqual(both.map { $0["label"] as? String }, ["Диаграмма последовательности", "Блок-схема"])
        XCTAssertEqual(both.map { $0["texts"] as? [String] }, [[], []], "nothing about one of two")
        XCTAssertFalse(try shown("0").contains(":::"))
        XCTAssertEqual(try selection("open"), [at("A-->B", text), 0], "the line of what is under the mouse")
        XCTAssertTrue(try shown("open").contains("::: mermaid\n\(small)\n:::"))
        let svg = try String(contentsOf: URL(fileURLWithPath: saved), encoding: .utf8)
        XCTAssertTrue(svg.contains(">one<") && svg.contains(">two<"), svg)
        XCTAssertTrue(isVisible(try diagram("live")))
        XCTAssertEqual(try texts("live"), try texts("bad"))
        XCTAssertFalse(try shown("bad").contains("```"))
        let bad = try diagram("bad")
        XCTAssertEqual(bad["picture"] as? Bool, true)
        XCTAssertEqual(bad["size"] as? [Double], both[0]["size"] as? [Double], "the old picture")
        let words = try texts("bad")
        XCTAssertTrue(words.contains { $0.hasPrefix("Строка 6") }, "\(words)")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    // FR-D23, FR-D24, AC-D7, AC-D8: the same questions as in the split, and nothing is asked for before the answer.
    func testPermissions() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc"), withIntermediateDirectories: true)
        _ = try file("side.puml", "class Side")
        let address = "https://example.com/a.puml"
        let text = "x\n\n" + block("!include ../side.puml", "plantuml") + "\n" + block("!include \(address)", "plantuml")
        let url = try file("doc/a.md", text)
        try launch([["op": "window-grow", "size": 300], open(url), command("test-web", "\(address)\ntext\nclass Far"), command("mode-wysiwyg"), formatted,
                    state("[Разрешить]", timeout: 40), state("[Загрузить]", timeout: 40), pause(300), md("0"),
                    press(0), drawn(1), md("files"),
                    press(0), drawn(2), pause(500), md("web"), action("saveDocument"), pause(300)])
        let asked = try diagrams("0").compactMap { $0["texts"] as? [String] }
        XCTAssertTrue(asked[0].contains { $0.hasSuffix("/side.puml") } && asked[0].contains("[Разрешить]"), "\(asked)")
        XCTAssertTrue(asked[1].contains(address) && asked[1].contains("[Загрузить]"), "\(asked)")
        XCTAssertEqual(try json("files.md")["requests"] as? [String], [])
        XCTAssertEqual(try json("web.md")["requests"] as? [String], [address])
        XCTAssertEqual(try diagrams("web").map { $0["texts"] as? [String] }, [[], []])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    // FR-D24: a button allows what stood there when it was pressed. Another answer that comes in between is not allowed unseen.
    func testAButtonIsAboutWhatWasSeen() throws {
        let seen = "https://example.com/seen.puml", unseen = "https://example.org/unseen.puml"
        try launch([open(try file("a.md", "x\n\n" + block("!include \(seen)", "plantuml"))), command("mode-wysiwyg"), formatted,
                    state("[Загрузить]", timeout: 40), pause(300), md("0"),
                    command("test-press-diagram", "0 \(unseen)"), pause(500), md("late"), pause(700), press(0), pause(500), md("again")])
        XCTAssertTrue(try texts("0").contains(seen))
        XCTAssertEqual(try json("late.md")["requests"] as? [String], [])
        let late = try texts("late")
        XCTAssertTrue(late.contains(unseen) && late.contains("[Загрузить]"), "\(late)")
        XCTAssertEqual(try json("again.md")["requests"] as? [String], [unseen], "now it was seen")
    }

    // IVZH-347: the second click of a double click does not answer the question that has just come. One after a pause does.
    func testTheSecondClick() throws { try checkTheSecondClick(underTheCode: false) }

    /// The same in the diagram under its code.
    func testTheSecondClickUnderTheCode() throws { try checkTheSecondClick(underTheCode: true) }

    private func checkTheSecondClick(underTheCode: Bool) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc"), withIntermediateDirectories: true)
        let first = "https://example.com/t.puml", second = "https://example.org/moved.puml"
        _ = try file("common.puml", "class Common")
        let text = "x\n\n" + block("!include ../common.puml\n!include \(first)", "plantuml")
        let double = command("test-press-diagram", "double")
        try launch([open(try file("doc/a.md", text)), command("test-web", "\(first)\nmoved\n\(second)"),
                    command("test-web", "\(second)\ntext\nclass Far"), command("mode-wysiwyg"), formatted, state("[Разрешить]", timeout: 40)]
                   + (underTheCode ? [select(at("common", text)), pause(300)] : []) + [ui("start"),
                    double, state("\"second\":1", timeout: 40), pause(1500), md("files"),
                    double, state("\"second\":2", timeout: 40), pause(1500), md("web"),
                    press(0), drawn(1), md("drawn"), ui("drawn")])
        for name in ["start", "drawn"] { XCTAssertEqual(try shown(name).contains("!include"), underTheCode, name) }
        let requests = { (name: String) in try self.json(name + ".md")["requests"] as? [String] }
        XCTAssertEqual(try requests("files"), [])
        XCTAssertTrue(try texts("files").contains(first) && texts("files").contains("[Загрузить]"))
        XCTAssertEqual(try requests("web"), [first])
        XCTAssertTrue(try texts("web").contains(second) && texts("web").contains("[Загрузить]"))
        XCTAssertEqual(try requests("drawn"), [first, second])
    }

    // AC-D16, FR-D18: a diagram without colors of its own follows the theme, one of the author stands on a sheet.
    func testThemes() throws {
        let text = "x\n\n" + block("graph TD; A-->B") + "\n" + block("%%{init: {\"theme\": \"dark\"}}%%\ngraph TD; A-->B")
        try launch([["op": "window-grow", "size": 300], ["op": "theme", "index": 1], open(try file("a.md", text)), command("mode-wysiwyg"), formatted,
                    drawn(2), pause(1000), md("light"), snapshot("light"),
                    ["op": "theme", "index": 2], pause(2000), md("dark"), snapshot("dark"), ["op": "theme", "index": 0]])
        for name in ["light", "dark"] {
            XCTAssertEqual(try diagrams(name).map { $0["back"] as? Int }, [0, 30], name)
            XCTAssertEqual(try diagrams(name).map { $0["ready"] as? Bool }, [true, true], name)
        }
        let a = try Data(contentsOf: root.appendingPathComponent("light.png")), b = try Data(contentsOf: root.appendingPathComponent("dark.png"))
        /// The brightest and the darkest place in a row through the first diagram, without the background around.
        func lines(_ data: Data) throws -> (dark: Int, light: Int) {
            let image = try XCTUnwrap(NSBitmapImageRep(data: data))
            var out = (dark: 0, light: 0)
            for y in stride(from: 0, to: image.pixelsHigh / 2, by: 2) {
                for x in stride(from: 140, to: 400, by: 2) {
                    let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.brightnessComponent ?? 0.5
                    if c < 0.3 { out.dark += 1 } else if c > 0.8 { out.light += 1 }
                }
            }
            return out
        }
        let light = try lines(a), dark = try lines(b)
        XCTAssertGreaterThan(light.light, light.dark)
        XCTAssertGreaterThan(dark.dark, dark.light)
    }

    // AC-D14: a word in the text and in hidden code. The search finds as many as in the source, "Replace All" is one step of Undo.
    func testFindAndReplace() throws {
        let text = "кот\n\n" + block("sequenceDiagram\n  кот->>B: Hello") + "\nкот\n"
        let dump = { (n: String) in ["op": "find-dump", "path": self.path(n)] as [String: Any] }
        try launch([open(try file("a.md", text)), ["op": "find", "path": "кот"], pause(200), dump("source"), command("mode-wysiwyg"), formatted, drawn,
                    ["op": "find", "path": "кот"], pause(200), dump("found"), action("findNextMatch"), action("findNextMatch"), pause(300), ui("match"), view("match"),
                    select(0), ["op": "find", "path": "кот", "text": "пёс"], action("replaceAllMatches"), pause(500), ui("replaced"), formatted, drawn, pause(300), md("replaced"),
                    action("undo"), pause(500), ui("undone"), md("undone")])
        XCTAssertEqual(try json("found")["status"] as? String, try json("source")["status"] as? String)
        XCTAssertTrue(try XCTUnwrap(json("found")["status"] as? String).contains("3"))
        XCTAssertEqual(try selection("match"), [at("кот->>", text), 3])
        XCTAssertTrue(try shown("match").contains("кот->>B"))
        XCTAssertEqual(try json("match.view")["caretVisible"] as? Bool, true)
        XCTAssertEqual(try self.text("replaced"), text.replacingOccurrences(of: "кот", with: "пёс"))
        XCTAssertEqual(try self.text("undone"), text)
        XCTAssertEqual(try json("undone.ui")["canUndo"] as? Bool, false)
        for name in ["replaced", "undone"] {
            XCTAssertEqual(try diagram(name)["picture"] as? Bool, true, name)
            XCTAssertFalse(try shown(name).contains("sequenceDiagram"), name)
        }
    }

    // A selection over a diagram has its source; several cursors show the code where they stand.
    func testSelectionsAndCursors() throws {
        let text = "above\n" + block(small) + "below\n"
        let board = NSPasteboard(name: NSPasteboard.Name("znotes-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        try launch([open(try file("a.md", text)), command("mode-wysiwyg"), formatted, drawn, select(2, at("below", text)), pause(200), md("over"), action("copy"), pause(200),
                    ["op": "block", "range": [0, 1, 6, 1]], pause(200), type("Z"), pause(500), ui("many"), action("undo"), pause(500), ui("undone")],
                   env: ["ZNOTES_TEST_PASTEBOARD": board.name.rawValue])
        XCTAssertTrue(isVisible(try diagram("over")))
        XCTAssertEqual(board.string(forType: .string), (text as NSString).substring(with: NSRange(location: 2, length: at("below", text))))
        XCTAssertEqual(try self.text("many").components(separatedBy: "Z").count, 8, "every line has got a letter")
        XCTAssertEqual(try self.text("undone"), text)
    }

    // FR-D17, FR-D19, FR-D22, the table of actions: zoom, the large window, a copy and a file, and the code stays hidden.
    func testActions() throws {
        let wide = "sequenceDiagram\n" + (0..<19).map { "  Participant\($0)->>Participant\($0 + 1): message \($0)" }.joined(separator: "\n")
        let text = "x\n\n" + block(wide) + "\nend\n", saved = path("saved.png")
        let board = NSPasteboard(name: NSPasteboard.Name("znotes-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let large = { (want: String) in ["op": "pluginUntil", "name": "\(self.id)/test-large", "path": self.path("until-\(UUID().uuidString)"), "pattern": want, "timeout": 10] as [String: Any] }
        try launch([open(try file("a.md", text)), command("mode-wysiwyg"), formatted, drawn, pause(300), md("0"),
                    command("diagram-in"), pause(500), md("in")] + (0..<20).map { _ in command("diagram-in") } + [pause(1000), md("most"), snapshot("most"),
                    command("diagram-fit"), pause(500), md("fit"), command("diagram-out"), pause(300), md("out"),
                    command("test-save-to", saved), command("diagram-copy"), uiUntil("toolbar", has: "Картинка скопирована"),
                    command("diagram-save"), uiUntil("toolbar", has: "Картинка сохранена"), ui("end"),
                    command("diagram-open"), large("\"open\":true"), command("test-large-key", "escape"), large("\"open\":false")],
                   env: ["ZNOTES_TEST_PASTEBOARD": board.name.rawValue])
        func number(_ name: String, _ key: String) throws -> Double { try XCTUnwrap(diagram(name)[key] as? Double) }
        func size(_ name: String, _ key: String) throws -> [Double] { try XCTUnwrap(diagram(name)[key] as? [Double]) }
        XCTAssertLessThan(try number("0", "zoom"), 1)
        XCTAssertEqual(try size("0", "area")[2], try size("0", "size")[0], accuracy: 1, "all of it is seen")
        XCTAssertEqual(try number("in", "zoom"), try number("0", "zoom") * 1.25, accuracy: 0.001)
        XCTAssertEqual(try number("most", "zoom"), 4)
        XCTAssertLessThan(try size("most", "area")[2], try size("most", "size")[0] / 2, "pixels only for what is seen")
        XCTAssertGreaterThan(try size("most", "pixels")[0], 0)
        XCTAssertEqual(try size("most", "frame")[0], try size("0", "frame")[0], accuracy: 20, "not wider than the text: a scroller comes or goes")
        XCTAssertEqual(try number("fit", "zoom"), try number("0", "zoom"), accuracy: 0.001)
        XCTAssertEqual(try number("out", "zoom"), try number("0", "zoom"), accuracy: 0.001)
        XCTAssertFalse(try shown("end").contains("sequenceDiagram"))
        XCTAssertNotNil(board.data(forType: .png))
        XCTAssertEqual(try board.data(forType: .png), try Data(contentsOf: URL(fileURLWithPath: saved)))
    }

    // MARK: The diagram under its code (IVZH-262)

    private var escape: [String: Any] { key("cancelOperation") }
    private func source(_ name: String) throws -> String { try XCTUnwrap(diagram(name)["of"] as? String) }

    // AC-D4, AC-D5, FR-D11, FR-D14: the diagram follows the code, an error leaves the last good one, Esc goes out.
    func testTheDiagramStaysUnderItsCode() throws {
        let code = "sequenceDiagram\n  Alice->>Bob: Hello", text = "x\n\n" + block(code) + "\nend\n"
        let url = try file("a.md", text), word = at("Hello", text)
        try launch([["op": "window-grow", "size": 200], open(url), command("mode-wysiwyg"), formatted, drawn, pause(500), md("0"),
                    click(at("```mermaid", text)), pause(300), md("open"), ui("open"), snapshot("open"),
                    select(word, 5), type("Hi"), state("Alice->>Bob: Hi", timeout: 20), pause(300), md("typed"), ui("typed"), view("typed"),
                    select(at("->>", text), 3), type("-"), state("последний верный", timeout: 20), pause(300), md("bad"), snapshot("bad"),
                    select(at("->>", text), 1), type("->>"), pause(1500), md("mended"),
                    escape, pause(300), ui("out"), md("out"), action("saveDocument"), pause(300)])
        for name in ["open", "typed", "bad", "mended", "out"] {
            XCTAssertTrue(isVisible(try diagram(name)), name)
            XCTAssertEqual(try diagram(name)["picture"] as? Bool, true, name)
            XCTAssertEqual(try diagram(name)["id"] as? Int, try diagram("0")["id"] as? Int, "the same view, \(name)")
        }
        XCTAssertEqual(try diagram("open")["frame"] as? [Double], try diagram("0")["frame"] as? [Double])
        XCTAssertTrue(try shown("open").contains(block(code)))
        XCTAssertEqual(try texts("typed"), [])
        XCTAssertEqual(try json("typed.view")["caretVisible"] as? Bool, true)
        XCTAssertEqual(try source("bad"), try source("typed"), "the last good one")
        XCTAssertTrue(try texts("bad").contains { $0.contains("последний верный") })
        XCTAssertFalse(try texts("bad").contains { $0.hasPrefix("code: ") })
        XCTAssertEqual(try texts("mended"), [])
        XCTAssertFalse(try shown("out").contains("```"))
        let new = text.replacingOccurrences(of: "Hello", with: "Hi")
        XCTAssertEqual(try selection("out"), [at("```\n\nend", new) + 4, 0])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), new, "only the edited line")
    }

    // FR-D10: a picture comes also while typing goes on, and a new block has nothing under it but its picture.
    func testTheDiagramIsDrawnWhileTyping() throws {
        let start = "x\n\n"
        // Longer than the two seconds of the requirement.
        let typing = (0..<25).flatMap { _ in [type("a"), pause(120)] }
        try launch([open(try file("a.md", start + "\nend\n")), command("mode-wysiwyg"), formatted, select((start as NSString).length), type("```mermaid\n\n```"),
                    select(at("mermaid", "x\n\n```mermaid") + 8), type("sequenceDiagram\n  A->>"), state("Mermaid", timeout: 20), md("first"), type("B: b"), drawn] + typing + [md("last")])
        XCTAssertFalse(try texts("first").contains { $0.hasPrefix("code: ") }, "the code is above it")
        let letters = try source("last").filter { $0 == "a" }.count
        XCTAssertGreaterThan(letters, 4, "drawn only after the typing")
    }

    // A new picture comes while letters are being composed: they stay marked, and the text gets them once.
    func testAPictureDoesNotStopAComposition() throws {
        let text = "x\n\n" + block(small) + "\nend\n", compose = { (s: String) -> [String: Any] in ["op": "compose", "text": s] }
        try launch([open(try file("a.md", text)), command("mode-wysiwyg"), formatted, drawn, select(at("B\n```", text) + 1), pause(300),
                    type("ar\n  C-->D"), compose("に"), pause(1500), md("in"), compose("にほ"), pause(600), compose("にほん"), ["op": "type", "text": "本", "flags": ["focus"]], pause(300), ui("out"), state("D本", timeout: 20), drawn])
        XCTAssertTrue(isVisible(try diagram("in")))
        XCTAssertEqual(try self.text("out"), text.replacingOccurrences(of: "-->B", with: "-->Bar\n  C-->D本"))
    }

    // AC-D15, FR-T6: the last block of a file, with a line break and without. The added line is a step of Undo of its own.
    func testLeavingTheLastBlock() throws {
        for (name, end) in [("bare", ""), ("eol", "\n")] {
            let text = "x\n```mermaid\n\(small)\n```" + end, last = at("B\n```", text) + 5
            try launch([open(try file(name + ".md", text)), command("mode-wysiwyg"), formatted, drawn, select(last), pause(300), md(name + "-in"),
                        key("moveDown"), pause(300), ui(name + "-down"), md(name + "-down")]
                       + (end.isEmpty ? [action("undo"), pause(300), ui(name + "-undone")] : [])
                       + [select(at("A-->", text)), pause(100), escape, pause(300), ui(name + "-escape"), view(name + "-escape")])
            XCTAssertTrue(isVisible(try diagram(name + "-in")))
            let after = "x\n```mermaid\n\(small)\n```\n", caret = [(after as NSString).length, 0]
            for step in ["-down", "-escape"] {
                XCTAssertEqual(try self.text(name + step), after)
                XCTAssertEqual(try selection(name + step), caret, name + step)
            }
            XCTAssertTrue(isVisible(try diagram(name + "-down")))
            XCTAssertEqual(try json(name + "-escape.view")["caretVisible"] as? Bool, true)
            if end.isEmpty { XCTAssertEqual(try self.text(name + "-undone"), text) }
        }
    }

    // The document gets higher for the diagram under its last line. When that happened in the middle of the layout, the text was
    // not drawn any more: there were only the pictures.
    func testTheTextIsDrawnAboveTheLastDiagram() throws {
        let code = "sequenceDiagram\n  Alice->>Bob: Hello\n  Bob-->>Alice: Hi"
        let text = "# MMMM\n\nMMMM\n\n" + block(code) + "\nMMMM\n\n" + "```plantuml\n\(c4)\n```"
        try launch([["op": "theme", "index": 1], ["op": "window-grow", "size": 300], open(try file("a.md", text)), command("mode-wysiwyg"), formatted, drawn(2), pause(800),
                    select(at("Hello", text)), pause(800), type("\n  Al->"), state("Показан последний"), pause(800), snapshot("before"),
                    select((text as NSString).length), pause(1000), snapshot("after"), ["op": "theme", "index": 0]])
        /// Dark places in the text area to the right of the line numbers and to the left of what is in the pictures.
        func ink(_ name: String) throws -> Int {
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: root.appendingPathComponent(name + ".png"))))
            let scale = CGFloat(image.pixelsWide) / 900
            var count = 0
            for y in Int(120 * scale)..<image.pixelsHigh - Int(40 * scale) {
                for x in Int(44 * scale)..<Int(90 * scale) where image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.brightnessComponent ?? 1 < 0.2 { count += 1 }
            }
            return count
        }
        XCTAssertGreaterThan(try ink("after"), try ink("before") / 2)
    }

    // A picture of a file with a diagram is no block: its line shows only the source, and the block next to it does not touch it.
    func testAPictureOfADiagramFileIsNotTouched() throws {
        _ = try file("x.puml", "@startuml\nBob -> Alice : file\n@enduml\n")
        let text = "x\n\n" + block(small) + "\n![](x.puml)\n\nend\n", url = try file("a.md", text)
        try launch([["op": "window-grow", "size": 300], open(url), command("mode-wysiwyg"), formatted, drawn, state("\"x.puml\":\"image (", timeout: 40), pause(1000), md("0"),
                    click(at("```mermaid", text)), pause(300), md("block"), select(at("-->", text) + 3), type("C"), state("-->CB", timeout: 20), pause(300), md("typed"),
                    escape, pause(300), ui("out"), select(at("![]", text) + 1), pause(300), ui("picture"), md("picture"), select(0), pause(300), md("end")])
        XCTAssertTrue(isVisible(try diagram("block")))
        XCTAssertFalse(try shown("out").contains("```"))
        XCTAssertTrue(try shown("picture").contains("![](x.puml)"))
        for name in ["block", "typed", "end"] {
            XCTAssertEqual(try json(name + ".md")["images"] as? NSObject, try json("0.md")["images"] as? NSObject, name)
        }
        XCTAssertNotNil(try json("0.md")["images"])
    }

    // MARK: In lists and quotes (IVZH-302)

    /// The block after `first`, with `next` before its other lines.
    private func inside(_ first: String, _ next: String, _ code: String) -> String {
        first + block(code).dropLast().replacingOccurrences(of: "\n", with: "\n" + next) + "\n"
    }

    // AC-D4, FR-D1, FR-D14, FR-D25: the diagram is in place of the code and under it, and only the edited lines are others.
    func testInListsAndQuotes() throws {
        let code = "sequenceDiagram\n  Alice->>Bob: Hello"
        let places = [("item", "- one\n\n  ", "  "), ("inner", "- one\n  - ", "    "), ("quote", "> one\n>\n> ", "> "), ("quotes", "> > ", "> > "),
                      ("both", "> - one\n>\n>   ", ">   ")]
        var steps: [[String: Any]] = [["op": "window-grow", "size": 200]], files: [(name: String, url: URL, text: String)] = []
        // Both line breaks in a list and in a quote.
        for (i, (name, first, next)) in places.enumerated() {
            let eol = i % 2 == 0 ? "\n" : "\r\n", text = ("x\n\n" + inside(first, next, code) + "\nend\n").replacingOccurrences(of: "\n", with: eol)
            let url = try file(name + ".md", text)
            files.append((name, url, text))
            steps += [open(url), command("mode-wysiwyg"), formatted, drawn, pause(200), md(name + "-0"), ui(name + "-0"),
                      click(at("```mermaid", text)), pause(200), md(name + "-open"), ui(name + "-open"),
                      select(at("Hello", text), 5), type("Hi"), state("Alice->>Bob: Hi", timeout: 20), pause(200), md(name + "-typed"),
                      escape, pause(200), ui(name + "-out"), md(name + "-out"), action("saveDocument"), pause(200)]
        }
        try launch(steps)
        for (name, url, text) in files {
            for step in ["-0", "-open", "-typed", "-out"] {
                XCTAssertTrue(isVisible(try diagram(name + step)), name + step)
                XCTAssertEqual(try texts(name + step), [], name + step)
                XCTAssertEqual(try diagram(name + step)["id"] as? Int, try diagram(name + "-0")["id"] as? Int, "the same view, \(name)\(step)")
            }
            XCTAssertEqual(try diagram(name + "-open")["frame"] as? [Double], try diagram(name + "-0")["frame"] as? [Double], name)
            for step in ["-0", "-out"] {
                let seen = try shown(name + step)
                XCTAssertFalse(seen.contains("```") || seen.contains("Alice"), "\(name): \(seen)")
            }
            XCTAssertTrue(try shown(name + "-open").contains("Alice->>Bob: Hello"), name)
            let caret = try selection(name + "-open")[0], new = text.replacingOccurrences(of: "Hello", with: "Hi") as NSString
            XCTAssertEqual((text as NSString).lineRange(for: NSRange(location: caret, length: 0)), (text as NSString).lineRange(for: NSRange(location: at("sequenceDiagram", text), length: 0)), name)
            XCTAssertEqual(try selection(name + "-out"), [NSMaxRange(new.lineRange(for: new.range(of: "```", options: .backwards))), 0], name)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), new as String, "only the edited line, \(name)")
        }
    }

    // AC-D15, FR-D11: the arrows go into the code and out of it, and an error leaves the last good picture.
    func testArrowsAndErrorsInAQuote() throws {
        for (name, first, next) in [("quote", "> ", "> "), ("item", "- ", "  ")] {
            let source = inside(first, next, small), text = "above\n\n" + source + "\nbelow\n", start = at(source, text)
            let end = start + (source as NSString).length - 1, lines = 4
            var steps: [[String: Any]] = [["op": "window-grow", "size": 200], open(try file(name + ".md", text)), command("mode-wysiwyg"), formatted, drawn, pause(300)]
            steps += [select(start - 1), key("moveDown"), pause(200), ui(name + "-in")]
            for _ in 0..<lines { steps.append(key("moveDown")) }
            steps += [pause(200), ui(name + "-down"), key("moveUp"), pause(200), ui(name + "-in-up")]
            for _ in 0..<lines { steps.append(key("moveUp")) }
            steps += [pause(200), ui(name + "-up")]
            steps += [select(at("-->", text), 3), type("--"), state("последний верный", timeout: 20), pause(300), md(name + "-bad")]
            steps += [escape, pause(300), md(name + "-out"), ui(name + "-out")]
            steps += [select(at("--", text), 2), type("-->"), pause(1500), md(name + "-mended")]
            try launch(steps)
            for step in ["-in", "-in-up"] {
                let caret = try selection(name + step)[0]
                XCTAssertTrue(start <= caret && caret <= end, "\(name)\(step) \(caret)")
                XCTAssertTrue(try shown(name + step).contains("graph TD"), name + step)
            }
            XCTAssertGreaterThan(try selection(name + "-down")[0], end, name)
            XCTAssertLessThan(try selection(name + "-up")[0], start, name)
            for step in ["-bad", "-out"] {
                XCTAssertEqual(try diagram(name + step)["picture"] as? Bool, true, name + step)
                XCTAssertTrue(try texts(name + step).contains { $0.hasPrefix("Строка ") }, name + step)
                XCTAssertFalse(try texts(name + step).contains { $0.hasPrefix("code: ") }, name + step)
            }
            XCTAssertFalse(try shown(name + "-out").contains("```"), name)
            XCTAssertEqual(try texts(name + "-mended"), [], name)
        }
    }

    func testACommandWithoutADiagram() throws {
        try launch([open(try file("a.md", "x[^1]\n\n[^1]: y\n\n" + inside("    ", "    ", small))), command("mode-wysiwyg"), formatted, command("diagram-in"), pause(300), ui("none"), md("none")])
        XCTAssertTrue(try XCTUnwrap(json("none.ui")["toolbar"] as? [[String: Any]]).contains { ($0["title"] as? String ?? "").hasPrefix("Нет диаграммы") })
        XCTAssertEqual(try diagrams("none").count, 0, "in a footnote it stays code")
    }

    // NFR-D3: pixels that are not on the screen are limited, together in all tabs. The places stay as they are.
    func testDiagramsOffTheScreenAreUnloaded() throws {
        let count = 24, room = 16 << 20
        // Nothing that has been on the screen waits for its picture or for its pixels.
        let settled = [pause(150), state("\"waiting\":0,", timeout: 40)]
        // About 9 MB each with the copy that the view has, and a quarter of that on a screen that is not Retina.
        func text(_ tab: Int) -> String {
            "x\n\n" + (0..<count).map { n in "## Part \(n)\n\n" + block("sequenceDiagram\n" + (0..<7).map { "  P\($0)->>P\($0 + 1): tab \(tab) message \(n)" }.joined(separator: "\n")) }.joined(separator: "\n") + "\nend\n"
        }
        var steps: [[String: Any]] = [["op": "window-width", "size": 1500], ["op": "window-grow", "size": 300]]
        for tab in 0..<2 {
            steps += [open(try file("\(tab).md", text(tab))), command("mode-wysiwyg"), formatted, command("test-hidden-room", "\(room)")]
            for n in 0..<count { steps += [["op": "scroll-text", "range": [at("## Part \(n)\n", text(tab)), 0]]] + settled }
            steps += [drawn(count), md("\(tab)"), ["op": "dump", "path": path("tabs-\(tab)")]]
        }
        steps += [["op": "select-tab", "index": 0], pause(500), ["op": "scroll-text", "range": [0, 0]]] + settled + [md("back")]
        try launch(steps)
        for name in ["0", "1", "back"] {
            let all = try diagrams(name)
            XCTAssertEqual(all.count, count)
            XCTAssertEqual(Set(all.compactMap { ($0["frame"] as? [Double])?[1] }).count, 1, "the same places, \(name)")
            let hidden = all.filter { !isVisible($0) }.compactMap { $0["bytes"] as? Int }.reduce(0, +)
            XCTAssertLessThanOrEqual(hidden, room, name)
            for d in all where isVisible(d) { XCTAssertGreaterThan(try XCTUnwrap(d["bytes"] as? Int), 0, name) }
        }
        XCTAssertTrue(try diagrams("1").contains { $0["bytes"] as? Int == 0 }, "the case is about more than the limit")
        let memory = try (0..<2).map { try XCTUnwrap(json("tabs-\($0)")["footprintMB"] as? Double) }
        XCTAssertLessThan(memory[1] - memory[0], 100, "MB after every tab: \(memory)")
    }
}
