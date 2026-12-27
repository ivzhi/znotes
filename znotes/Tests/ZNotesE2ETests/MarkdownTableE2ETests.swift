import AppKit
import XCTest

/// End-to-end tests of tables in the WYSIWYG mode: files, sessions, Undo, the ways in and out. Every key is in
/// `TableCellTests` and `TableCommandTests`. Numbers in comments are the criteria of the plan.
final class MarkdownTableE2ETests: MarkdownTestCase {
    private let table = "| a | b |\n|---|---|\n| c | d |\n| e | f |"
    private var formatted: [String: Any] { state("\"formatted\":true") }
    private func select(_ location: Int, _ length: Int = 0) -> [String: Any] { ["op": "select", "range": [location, length]] }
    private func click(_ location: Int) -> [String: Any] { ["op": "click", "range": [location]] }
    private func action(_ name: String) -> [String: Any] { ["op": "action", "name": name + ":"] }
    /// A key command, where the focus is.
    private func key(_ name: String) -> [String: Any] { ["op": "command", "name": name + ":"] }
    private func type(_ text: String) -> [String: Any] { ["op": "type", "text": text, "flags": ["focus"]] }
    private func compose(_ text: String) -> [String: Any] { ["op": "compose", "text": text] }
    private var save: [[String: Any]] { [["op": "save"], pause(200)] }
    private func after(_ part: String, _ text: String) -> Int { NSMaxRange((text as NSString).range(of: part)) }

    private func ui<T>(_ name: String, _ key: String, _: T.Type = T.self, line: UInt = #line) throws -> T {
        try XCTUnwrap(json(name + ".ui")[key] as? T, "\(name), \(key)", line: line)
    }
    private func text(_ name: String) throws -> String { try ui(name, "text") }
    private func tables(_ name: String) throws -> [[String]] { try ui(name, "tables") }
    private func contents(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    // 36, FR-T3, FR-T4, AC-T2: the file differs only in one cell, whatever is typed and deleted there.
    func testOneCellOfTheFileChanges() throws {
        let text = "x\n\n|  a|b   |\n|:--|---|\n| c   |   d\\|e |\n\nend\n"
        let a = try file("a.md", text)
        var steps = [open(a), command("mode-wysiwyg"), formatted, click(after("| c", text) - 1), key("moveToEndOfLine"), type("1|2"), ui("typed")] + save
        steps += [["op": "snapshot"], type("\\"), ui("slash")] + save + [ui("saved")]
        try launch(steps)
        XCTAssertEqual(try self.text("typed"), text.replacingOccurrences(of: "| c ", with: "| c1\\|2 "))
        XCTAssertEqual(try contents(a), text.replacingOccurrences(of: "| c ", with: "| c1\\|2\\ "))
        XCTAssertEqual(try tables("saved"), [["a", "b", "c1\\|2\\", "d|e"]])
        XCTAssertEqual(try ui("saved", "focus"), "TableCellEditor")
        XCTAssertEqual(try ui("saved", "cell"), [1, 0])

        let b = try file("b.md", text), end = after("d\\|e", text)
        try launch([open(b), command("mode-wysiwyg"), formatted, select(end), key("deleteBackward"), key("deleteBackward")] + save + [ui("pair")])
        XCTAssertEqual(try contents(b), text.replacingOccurrences(of: "d\\|e", with: "d"), "the pair goes as a whole")
        let c = try file("c.md", text.replacingOccurrences(of: "d\\|e", with: "d\\\\\\|"))
        try launch([open(c), command("mode-wysiwyg"), formatted, select(after("d\\\\\\|", contents(c))), key("deleteBackward"), key("deleteBackward")] + save + [ui("last")])
        XCTAssertEqual(try contents(c), text.replacingOccurrences(of: "d\\|e", with: "d\\"), "a backslash is left, and the space after it")
        XCTAssertEqual(try tables("last").first?.count, 4)
    }

    // 39, FR-W20: one Undo for the text and the cells.
    func testUndoGoesBackToTheCell() throws {
        let text = "x\n\n\(table)\n\nend"
        var steps = [open(try file("a.md", text)), command("mode-wysiwyg"), formatted, select(after("| c", text)), type("1"), select(0), type("2"), ui("typed")]
        steps += [action("undo"), action("undo"), ui("undone"), action("redo"), action("redo"), ui("redone")]
        try launch(steps)
        XCTAssertEqual(try self.text("typed"), "2" + text.replacingOccurrences(of: "| c", with: "| c1"))
        XCTAssertEqual(try self.text("undone"), text)
        XCTAssertEqual(try ui("undone", "cell"), [1, 0])
        XCTAssertEqual(try ui("undone", "focus"), "TableCellEditor")
        XCTAssertEqual(try self.text("redone"), try self.text("typed"))
    }

    // 41: ⌘S, another tab, ⌘Q: the letters of an unfinished input are in the document.
    func testUnfinishedInputIsKept() throws {
        let text = "x\n\n\(table)\n", done = text.replacingOccurrences(of: "| c", with: "| cにほ")
        let a = try file("a.md", text), b = try file("b.md", text), c = try file("c.md", text)
        func start(_ url: URL) -> [[String: Any]] { [open(url), command("mode-wysiwyg"), formatted, select(after("| c", text)), compose("にほ")] }
        try launch(start(a) + [ui("composing")] + save + start(b) + [["op": "select-tab", "index": 0], ["op": "select-tab", "index": 1], ui("tab")] + start(c))
        XCTAssertEqual(try self.text("composing"), text)
        XCTAssertEqual(try contents(a), done, "⌘S")
        XCTAssertEqual(try self.text("tab"), done, "another tab")
        try launch([pause(300), ui("again")])
        XCTAssertEqual(try self.text("again"), done, "⌘Q")
    }

    // 47, FR-T6: ways out at the end of the file, and the word typed there is a paragraph of its own.
    func testWayOutOfTheLastTable() throws {
        for (n, keyName) in ["insertNewline", "cancelOperation", "moveDown"].enumerated() {
            let a = try file("\(n).md", table)
            try launch([open(a), command("mode-wysiwyg"), formatted, select(after("| f", table)), key(keyName), ui("out"), type("word"), formatted, ui("typed")] + save)
            XCTAssertEqual(try text("out"), table + "\n", keyName)
            XCTAssertEqual(try contents(a), table + "\n\nword", keyName)
            XCTAssertEqual(try tables("typed"), [["a", "b", "c", "d", "e", "f"]])
        }
        // In the middle, right above a paragraph.
        let tight = table + "\n\nend"
        let b = try file("b.md", tight)
        try launch([open(b), command("mode-wysiwyg"), formatted, select(after("| f |", tight) + 1), type("word"), formatted, ui("tight")] + save)
        XCTAssertEqual(try contents(b), table + "\n\nword\n\nend")
        XCTAssertEqual(try tables("tight").first?.count, 6)
    }

    // 54, FR-W19: a replacement is literal in cells, too, and is one step.
    func testReplaceAll() throws {
        let text = "one c\n\n\(table)\n\nc end"
        func replace(_ with: String) -> [[String: Any]] {
            [["op": "find", "path": "c", "text": with], pause(300), ui("found"), action("replaceAllMatches"), pause(300), action("closeFindBar"), select(0), formatted, pause(100)]
        }
        try launch([open(try file("a.md", text)), command("mode-wysiwyg"), formatted] + replace("X") + [ui("plain"), action("undo"), select(0), formatted, ui("undone")]
                   + replace("p|q") + [ui("bar"), action("undo"), select(0), formatted, pause(100), ui("back")])
        XCTAssertEqual(try self.text("plain"), text.replacingOccurrences(of: "c", with: "X"))
        XCTAssertEqual(try tables("plain"), [["a", "b", "X", "d", "e", "f"]])
        XCTAssertEqual(try self.text("undone"), text)
        XCTAssertEqual(try self.text("bar"), text.replacingOccurrences(of: "c", with: "p|q"))
        XCTAssertEqual(try tables("bar"), [], "a cell too many: the source")
        XCTAssertEqual(try self.text("back"), text)
        XCTAssertEqual(try tables("back"), [["a", "b", "c", "d", "e", "f"]])
        XCTAssertEqual(try ui("back", "canUndo"), false)
    }

    // 57: the plugin is turned off or panics while an input method is at work in a cell.
    func testPluginEndsInACell() throws {
        let text = "x\n\n\(table)\n"
        for (name, end) in [("off", ["op": "disablePlugin", "name": id]), ("panic", command("test-panic"))] as [(String, [String: Any])] {
            try launch([open(try file(name + ".md", text)), command("mode-wysiwyg"), formatted, select(after("| c", text)), type("1"), compose("に"),
                        end, pluginIsOff, ui(name), type("!"), ui(name + "-typed"), action("undo"), action("undo"), action("undo"), ui(name + "-undone")])
            XCTAssertEqual(try self.text(name), text.replacingOccurrences(of: "| c", with: "| c1に"), name)
            XCTAssertEqual(try tables(name), [], name)
            XCTAssertEqual(try ui(name, "focus"), "ZTextView", name)
            XCTAssertEqual(try self.text(name + "-typed"), text.replacingOccurrences(of: "| c", with: "| c1に!"), name)
            XCTAssertEqual(try self.text(name + "-undone"), text, name)
            try? FileManager.default.removeItem(atPath: path("support"))
        }
    }

    // AC-T5: what is typed in a cell is in the session after `kill -9`.
    func testKilledInACell() throws {
        let text = "x\n\n\(table)\n"
        try launch([open(try file("a.md", text)), command("mode-wysiwyg"), formatted, select(after("| c", text)), type("typed"), sessionWritten,
                    ["op": "mark", "path": path("ready")], pause(60_000) /* killed meanwhile */], killWhen: "ready")
        try launch([formatted, ui("again")])
        XCTAssertEqual(try self.text("again"), text.replacingOccurrences(of: "| c", with: "| ctyped"))
        XCTAssertEqual(try tables("again").first?[2], "ctyped")
    }

    // 1, AC-C4, AC-T7: around all the modes with the same bytes, also with uneven and short rows.
    func testModesDoNotChangeTheFile() throws {
        let text = "|a|  b |\r\n|--|:-:|\r\n| 1\r\n\r\nx | y\r\n- | -\r\n1 | 2 | 3\r\n"
        let a = try file("a.md", text)
        try launch([open(a), command("mode-wysiwyg"), formatted, ui("grid"), command("mode-split"), pause(300), command("mode-source"), command("mode-wysiwyg"), formatted, ui("round")])
        XCTAssertEqual(try tables("grid").first, ["a", "b", "1", ""])
        XCTAssertEqual(try self.text("round"), text)
        XCTAssertEqual(try ui("round", "dirty"), false)
        XCTAssertEqual(try ui("round", "canUndo"), false)
        XCTAssertEqual(try contents(a), text)
    }

    // 51, FR-T10: when a table is a grid and when it is its source.
    func testViews() throws {
        let text = "x\n\n\(table)\n\nm\n\n| p | q |\n|---|---|\n| r | s |\n\nend"
        let first = after("| c", text)
        var steps = [open(try file("a.md", text)), command("mode-wysiwyg"), formatted, ui("opened"), select(first), command("table-source"), ui("source"), select(0), ui("left")]
        // Deleted and brought back as a whole.
        steps += [select(3, (table as NSString).length), key("deleteBackward"), formatted, ui("deleted"), action("undo"), formatted, ui("restored")]
        // A part is broken and mended by hand.
        steps += [select(first), command("table-source"), select(first), type("|"), formatted, select(0), formatted, ui("broken"),
                  select(first + 1), key("deleteBackward"), formatted, ui("mended"), select(0), formatted, ui("mended-left")]
        steps += [command("mode-source"), ui("off"), command("mode-wysiwyg"), formatted, ui("mode")]
        try launch(steps)
        for (name, count) in [("opened", 2), ("source", 1), ("left", 2), ("deleted", 1), ("restored", 2), ("broken", 1), ("mended", 1), ("mended-left", 2), ("off", 0), ("mode", 2)] {
            XCTAssertEqual(try tables(name).count, count, name)
        }
        XCTAssertEqual(try self.text("mended-left"), text)
        try launch([pause(300), formatted, ui("session")])
        XCTAssertEqual(try tables("session").count, 2, "a restored session")
    }

    // AC-T1, FR-T1, 2, 3: the button and its window in both languages; the cursor is in the first cell. With the keyboard only.
    func testNewTable() throws {
        for (language, button, texts) in [("ru", "Таблица…", ["Таблица", "Вставить", "Отмена"]), ("en", "Table…", ["Table", "Insert", "Cancel"])] {
            let a = try file(language + ".md", "one\n")
            try launch([open(a), command("mode-wysiwyg"), state("\"toolbox\":true"), ui("bar"), select(3), ["op": "toolbarClick", "name": "table"], formUntil("\"open\":true"),
                        command("test-form-state", path("form.json")), command("test-form-press", "0"), pause(300), formatted, ui("new"),
                        type("h"), key("insertTab"), key("insertTab"), key("insertTab"), type("z"), ui("typed")] + save, env: ["ZNOTES_LANG": language])
            let items = try XCTUnwrap(json("bar.ui")["toolbar"] as? [[String: Any]])
            XCTAssertEqual(items.first { $0["id"] as? String == "table" }?["title"] as? String, button)
            let form = try json("form.json")
            XCTAssertEqual([form["title"] as? String] + (form["buttons"] as? [String] ?? []), texts)
            XCTAssertEqual(try tables("new"), [Array(repeating: "", count: 9)], "the header and two rows")
            XCTAssertEqual(try ui("new", "cell"), [0, 0])
            XCTAssertEqual(try ui("new", "focus"), "TableCellEditor")
            XCTAssertEqual(try tables("typed"), [["h", "", "", "z", "", "", "", "", ""]])
            XCTAssertEqual(try String(text("typed").prefix(10)), "one\n\n| h |")
            try? FileManager.default.removeItem(atPath: path("support"))
        }
    }

    // 2, 48: the commands of rows and columns in the menu, in both languages; the menus know that the cursor is in a cell.
    func testCommandsInTheMenu() throws {
        let text = "x\n\n\(table)\n"
        for (language, names) in [("ru", ["Удалить таблицу", "Показать исходник таблицы"]), ("en", ["Delete Table", "Show Table Source"])] {
            try launch([open(try file("a.md", text)), command("mode-wysiwyg"), formatted, select(after("| c", text)), ui("cell")], env: ["ZNOTES_LANG": language])
            let menu = titles(try ui("cell", "menu"))
            for name in names { XCTAssertTrue(menu.contains(name), name) }
            try? FileManager.default.removeItem(atPath: path("support"))
        }
    }
}
