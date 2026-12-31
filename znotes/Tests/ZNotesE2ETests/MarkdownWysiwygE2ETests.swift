import AppKit
import XCTest

/// End-to-end tests of the WYSIWYG mode of the Markdown plugin. Buttons, restarts, closed tabs, files and Undo in all three modes
/// are in `MarkdownE2ETests`. The names in comments are criteria of the requirements (AC-…) and of the plan (numbers).
final class MarkdownWysiwygE2ETests: MarkdownTestCase {
    private var formatted: [String: Any] { state("\"formatted\":true") }
    private func select(_ location: Int, _ length: Int = 0) -> [String: Any] { ["op": "select", "range": [location, length]] }
    private func action(_ name: String) -> [String: Any] { ["op": "action", "name": name + ":"] }
    private func key(_ name: String) -> [String: Any] { ["op": "command", "name": name + ":"] }
    private func type(_ text: String) -> [String: Any] { ["op": "type", "text": text] }
    private func at(_ part: String, _ text: String) -> Int { (text as NSString).range(of: part).location }
    private func shown(_ name: String) throws -> String { try XCTUnwrap(json(name + ".ui")["shownText"] as? String) }
    private func text(_ name: String) throws -> String { try XCTUnwrap(json(name + ".ui")["text"] as? String) }
    private func images(_ name: String) throws -> [String: String] { try XCTUnwrap(json(name + ".md")["images"] as? [String: String]) }
    private func visible(_ name: String) throws -> NSRange {
        let r = try XCTUnwrap(json(name + ".ui")["visibleRange"] as? [Int])
        return NSRange(location: r[0], length: r[1])
    }

    /// Like `launch`, with a clipboard of its own.
    private func launchWithPasteboard(_ steps: [[String: Any]], _ use: (NSPasteboard) throws -> Void) throws {
        let board = NSPasteboard(name: NSPasteboard.Name("znotes-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        try launch(steps, env: ["ZNOTES_TEST_PASTEBOARD": board.name.rawValue])
        try use(board)
    }

    // MARK: The mode

    // AC-C3 for this mode, AC-W1, 2: a new file opens in it, marks are hidden but on the caret's line. In English.
    func testNewFileOpensFormatted() throws {
        let text = "# A\n\n**b** c"
        let a = try file("a.md", text), b = try file("b.md", text)
        try launch([open(a), ["op": "toolbarClick", "name": "wysiwyg"], formatted, ui("a")], env: ["ZNOTES_LANG": "en"])
        try launch([open(b), formatted, ui("first"), select(at("c", text)), ui("third"), command("open-link"), pause(200), ui("no-link")],
                   env: ["ZNOTES_LANG": "en"])
        XCTAssertEqual(try pressed("a"), ["wysiwyg"])
        XCTAssertEqual(try shown("first"), "# A\n\nb c")
        XCTAssertEqual(try shown("third"), "A\n\n**b** c")
        for s in ["first", "third"] {
            XCTAssertEqual(try self.text(s), text)
            XCTAssertEqual(try json(s + ".ui")["dirty"] as? Bool, false)
        }
        let menu = titles(try XCTUnwrap(json("first.ui")["menu"] as? [[String: Any]]))
        XCTAssertTrue(menu.contains("WYSIWYG") && menu.contains("Open Link"), "\(menu)")
        let buttons = try XCTUnwrap(json("no-link.ui")["toolbar"] as? [[String: Any]]).compactMap { $0["title"] as? String }
        XCTAssertEqual(buttons.prefix(4), ["Source", "Split", "WYSIWYG", "The cursor is not on a link"], "before the toolbox: seen in a narrow window")
    }

    // AC-W11, FR-W5: what is not finished and HTML are shown, and can be edited.
    func testUnfinishedMarkup() throws {
        let text = "x\n\n**open and `half\n\n<div>\n**b**\n</div>\n\n[a]: http://a.example\n\n``` swift\ncode **b**"
        try launch([open(try file("a.md", text)), command("mode-wysiwyg"), formatted, ui("0"),
                    select(at("half", text)), type("!"), formatted, select(0), ui("1")])
        // The fence of an open block is a mark like any other: there is one, and it is the whole construction.
        for part in ["**open and `half", "<div>\n**b**\n</div>", "[a]: http://a.example", "code **b**"] {
            XCTAssertTrue(try shown("0").contains(part), part)
        }
        XCTAssertEqual(try self.text("1"), text.replacingOccurrences(of: "half", with: "!half"))
        XCTAssertTrue(try shown("1").contains("**open and `!half"))
    }

    // 8, FR-C6: the caret's line stays on the screen in both directions; if it was not there, the first line stays.
    func testModeChangeKeepsThePlace() throws {
        let long = (0..<300).map { "## Heading \($0)\n\n**\($0)** " + String(repeating: "[long](http://a.example/long/address) line ", count: 12) }.joined(separator: "\n\n")
        let caret = at("**150**", long) + 4
        try launch([open(try file("a.md", long)), ["op": "scroll", "at": 0.5], pause(200), ui("far-0"),
                    command("mode-wysiwyg"), formatted, pause(200), ui("far-1"), command("mode-source"), pause(200), ui("far-2"),
                    select(caret - 1), key("moveRight"), pause(100), ui("near-0"),
                    command("mode-wysiwyg"), formatted, pause(200), ui("near-1"), command("mode-source"), pause(200), ui("near-2")])
        for n in 1...2 {
            XCTAssertLessThan(try abs(visible("far-\(n)").location - visible("far-0").location), 600, "within a paragraph, \(n)")
        }
        for n in 0...2 { XCTAssertTrue(try visible("near-\(n)").contains(caret), "\(n)") }
        XCTAssertEqual(try json("near-2.ui")["selection"] as? [Int], [caret, 0])
    }

    // 8: the same far from the start of a longer text, both ways and again. TextKit looked for the old place without an end.
    func testModeChangeInALongDocument() throws {
        let long = (0..<1500).map { "## Heading \($0)\n\n**\($0)** " + String(repeating: "[long](http://a.example/long/address) line ", count: 12) }.joined(separator: "\n\n")
        var steps: [[String: Any]] = [open(try file("a.md", long)), ["op": "scroll", "at": 0.5], pause(200), ui("0")]
        steps += [command("mode-wysiwyg"), formatted, pause(200), ui("1"), command("mode-source"), pause(200), ui("2")]
        steps += [command("mode-wysiwyg"), formatted, pause(200), ui("3")]
        try launch(steps)
        for n in 1...3 {
            XCTAssertLessThan(try abs(visible("\(n)").location - visible("0").location), 600, "within a paragraph, \(n)")
        }
    }

    // The font is remembered for each mode, also through a restart. A session without the new key: the main font in WYSIWYG.
    func testFontOfEachModeIsRestored() throws {
        func tab(_ name: String) throws -> [String: Any] {
            let windows = try XCTUnwrap(json(name)["windows"] as? [[String: Any]])
            return try XCTUnwrap((windows.first?["tabs"] as? [[String: Any]])?.first)
        }
        func font(_ name: String) throws -> String { try XCTUnwrap(tab(name)["font"] as? String) }
        func dump(_ name: String) -> [String: Any] { ["op": "dump", "path": path(name)] }
        let toggle = action("toggleMonospacedFont"), a = try file("a.md", "word **b**\r\n")
        try launch([open(a), command("mode-source"), dump("source"), command("mode-wysiwyg"), formatted, dump("new"), sessionWritten])
        let mono = try font("source"), main = try font("new")
        XCTAssertNotEqual(mono, main)

        // As the version before wrote it.
        let journal = root.appendingPathComponent("support/session/session.json")
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        var windows = try XCTUnwrap(state["windows"] as? [[String: Any]])
        var tabs = try XCTUnwrap(windows[0]["tabs"] as? [[String: Any]])
        XCTAssertNotNil(tabs[0].removeValue(forKey: "formattedMonospaced"))
        tabs[0]["monospaced"] = false
        windows[0]["tabs"] = tabs
        state["windows"] = windows
        try JSONSerialization.data(withJSONObject: state).write(to: journal)

        try launch([formatted, dump("old"), toggle, dump("toggled"), command("mode-source"), dump("old-source"),
                    command("mode-wysiwyg"), formatted, sessionWritten])
        XCTAssertEqual(try font("old"), main)
        XCTAssertEqual(try font("toggled"), mono)
        XCTAssertEqual(try font("old-source"), main, "the source keeps its choice")
        try launch([formatted, dump("restored"), command("mode-source"), dump("restored-source")])
        XCTAssertEqual(try font("restored"), mono)
        XCTAssertEqual(try font("restored-source"), main)
        XCTAssertEqual(try tab("restored-source")["dirty"] as? Bool, false)
        XCTAssertEqual(try Data(contentsOf: a), Data("word **b**\r\n".utf8))
    }

    // 24, AC-C6: without the plugin there is the source; the text and Undo are the same. With it again the mode is back.
    func testDisableAndEnable() throws {
        try launch([open(try file("a.md", "x\n\n**b**")), type("y"), command("mode-wysiwyg"), formatted, ui("before"),
                    ["op": "disablePlugin", "name": id], ui("off"),
                    ["op": "enablePlugin", "name": id], pause(200), formatted, ui("on"), md("on"), action("undo"), ui("undone")])
        XCTAssertEqual(try shown("before"), "yx\n\nb")
        XCTAssertEqual(try shown("off"), "yx\n\n**b**")
        XCTAssertEqual(try toolbar("off"), [])
        XCTAssertEqual(try json("off.ui")["canUndo"] as? Bool, true)
        XCTAssertEqual(try shown("on"), "yx\n\nb")
        XCTAssertEqual(try json("on.md")["mode"] as? String, "wysiwyg")
        XCTAssertEqual(try text("undone"), "x\n\n**b**")
    }

    // Two windows: the plugin hears of the active tab of only one. Both tabs are formatted when it is turned on and after a
    // restart, other tabs are not read; and the button works in either window.
    func testTwoWindows() throws {
        let files = try (0..<4).map { try file("\($0).md", "x\n\n**b\($0)**") }
        func both(_ name: String) -> [[String: Any]] {
            (0..<2).map { ["op": "pluginState", "path": path("\(name)-\($0).ui"), "window": $0] }
        }
        func on(_ window: Int, _ step: [String: Any]) -> [String: Any] { step.merging(["window": window]) { $1 } }
        var steps: [[String: Any]] = [on(0, open(files[0])), on(0, command("mode-wysiwyg")), on(0, open(files[1]))]
        steps += [["op": "action", "name": "newWindow:"], pause(300), on(1, open(files[2])), on(1, open(files[3])), pause(300)]
        steps += both("opened")
        steps += [["op": "disablePlugin", "name": id], pause(200)]
        steps += both("off")
        steps += [["op": "enablePlugin", "name": id], on(0, formatted), on(1, formatted)]
        steps += both("on")
        steps.append(pause(500))
        try launch(steps)
        steps = [on(0, formatted), on(1, formatted)]
        steps += both("restarted")
        for w in 0..<2 { steps.append(on(w, command("mode-source"))) }
        steps += both("source")
        for w in 0..<2 { steps += [on(w, ["op": "toolbarClick", "name": "wysiwyg"]), pause(200)] }
        steps += both("clicked")
        try launch(steps)
        for w in 0..<2 {
            for s in ["opened", "on", "restarted", "clicked"] {
                XCTAssertFalse(try shown("\(s)-\(w)").contains("**"), "\(s), window \(w)")
                XCTAssertTrue(try text("\(s)-\(w)").contains("**"), "\(s), window \(w)")
            }
            for s in ["off", "source"] { XCTAssertTrue(try shown("\(s)-\(w)").contains("**"), "\(s), window \(w)") }
        }
        let read = try (0..<2).map { try XCTUnwrap(json("restarted-\($0).ui")["tabsReadFromDisk"] as? Int) }
        XCTAssertLessThanOrEqual(read.max() ?? 9, 1, "only the tab on the screen")
    }

    // MARK: Editing

    // 11, FR-W7: the clipboard gets the source with the marks that are not shown.
    func testCopyGivesTheSource() throws {
        let text = "x\n\n**bold** [link](http://a.example) `c`\n\nend"
        let line = "**bold** [link](http://a.example) `c`"
        try launchWithPasteboard([open(try file("a.md", text)), command("mode-wysiwyg"), formatted, ui("0"),
                                  // Upwards: the caret is in the line above, but both ends of a selection show their lines; so take all.
                                  action("selectAll"), action("copy"), ["op": "key", "name": "cmd+c"], pause(200)]) { board in
            XCTAssertFalse(try shown("0").contains("**"))
            XCTAssertEqual(board.string(forType: .string), text)
        }
        try launchWithPasteboard([select(0, at("end", text)), ui("1"), action("copy"), pause(200)]) { board in
            XCTAssertFalse(try shown("1").contains(line), "the line in the middle has hidden marks")
            XCTAssertEqual(board.string(forType: .string), "x\n\n\(line)\n\n")
        }
    }

    // 12, AC-W9, FR-W19: the search sees the source; a match in a hidden address shows the line and is selected.
    func testFind() throws {
        let text = "x\n\n**кот** кот\n\n[x](http://кот.рф)\n"
        let dump = { (n: String) in ["op": "find-dump", "path": self.path(n)] as [String: Any] }
        let next = action("findNextMatch")
        try launch([open(try file("a.md", text)), ["op": "find", "path": "кот"], pause(200), dump("source"),
                    command("mode-wysiwyg"), formatted, ["op": "find", "path": "кот"], pause(200), dump("found"),
                    ui("1"), next, pause(100), ui("2"), next, pause(100), ui("3"), next, pause(100), ui("4")])
        XCTAssertEqual(try json("found")["status"] as? String, try json("source")["status"] as? String)
        XCTAssertTrue(try XCTUnwrap(json("found")["status"] as? String).contains("3"))
        var matches: Set<Int> = []
        for n in 1...4 {
            let selection = try XCTUnwrap(json("\(n).ui")["selection"] as? [Int])
            guard selection[1] > 0 else { continue } // the first one may be only marked until "Next"
            matches.insert(selection[0])
            XCTAssertEqual((text as NSString).substring(with: NSRange(location: selection[0], length: selection[1])), "кот")
            if selection[0] > at("[x]", text) {
                XCTAssertTrue(try shown("\(n)").contains("[x](http://кот.рф)"))
                XCTAssertTrue(try shown("\(n)").contains("\nкот кот"))
            } else {
                XCTAssertTrue(try shown("\(n)").contains("**кот** кот"))
                XCTAssertFalse(try shown("\(n)").contains("рф"))
            }
        }
        XCTAssertEqual(matches, [at("кот**", text), at("кот\n", text), at("кот.рф", text)])
    }

    // 13: the same text as in the source, one step of Undo.
    func testReplaceAll() throws {
        let text = "x\n\n**кот** кот\n\n[x](http://кот.рф)\n\n`кот`\n"
        for mode in ["source", "wysiwyg"] {
            var steps: [[String: Any]] = [open(try file(mode + ".md", text)), command("mode-" + mode)]
            if mode == "wysiwyg" { steps.append(formatted) }
            steps += [["op": "find", "path": "кот", "text": "пёс"], action("replaceAllMatches"), pause(200), ui(mode),
                      action("undo"), pause(100), ui(mode + "-undone")]
            try launch(steps)
            XCTAssertEqual(try self.text(mode), text.replacingOccurrences(of: "кот", with: "пёс"), mode)
            XCTAssertEqual(try self.text(mode + "-undone"), text, mode)
            XCTAssertEqual(try json(mode + "-undone.ui")["canUndo"] as? Bool, false, mode)
        }
    }

    // 14, FR-W10: with the mouse and with the keyboard. One character changes; the selection and the scroll position stay.
    func testCheckBox() throws {
        let text = (0..<200).map { "- [\($0 % 3 == 0 ? "x" : " ")] item **\($0)**" }.joined(separator: "\n")
        let box = at("[ ] item **100**", text), caret = at("**101**", text)
        try launch([open(try file("a.md", text)), command("mode-wysiwyg"), formatted, select(caret, 3), ["op": "scroll-text", "range": [at("- [ ] item **95**", text), 0]],
                    pause(200), ui("0"), ["op": "click", "range": [box]], ui("1"), action("undo"), ui("2"),
                    // The command works on the line of the caret, as the menu does.
                    select(at("**100**", text)), action("toggleListItemDone"), ui("3"), action("undo"), ui("4")])
        let done = (text as NSString).replacingCharacters(in: NSRange(location: box, length: 3), with: "[x]")
        XCTAssertEqual(try self.text("1"), done)
        XCTAssertEqual(try json("1.ui")["selection"] as? [Int], [caret, 3])
        XCTAssertEqual(try visible("1"), try visible("0"))
        XCTAssertEqual(try self.text("2"), text)
        XCTAssertEqual(try json("2.ui")["canUndo"] as? Bool, false, "it was one step")
        XCTAssertEqual(try self.text("3"), done)
        XCTAssertEqual(try self.text("4"), text)
    }

    // 14: every box that is drawn works, also where znotes itself sees no check list.
    func testEveryKindOfCheckBox() throws {
        let items = ["- [ ] a", "1. [ ] a", "1) [ ] a", "> - [ ] a", "- - [ ] a", "-   [ ] a", "* [ ] a", "+ [ ] a", "\t1. [ ] a", "- a\n    1. [x] a"]
        let text = "x\n\n" + items.joined(separator: "\n\n<!-- -->\n\n") + "\n"
        var steps: [[String: Any]] = [open(try file("a.md", text)), command("mode-wysiwyg"), formatted, ui("0")]
        let expression = try NSRegularExpression(pattern: "\\[[ x]\\] a")
        let boxes = expression.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range.location)
        for b in boxes { steps += [["op": "scroll-text", "range": [b, 0]], ["op": "click", "range": [b]], formatted] }
        steps.append(ui("1"))
        for _ in boxes { steps += [action("undo"), pause(50)] }
        steps.append(ui("2"))
        try launch(steps)
        XCTAssertEqual(boxes.count, items.count)
        let drawn = try shown("0")
        for (i, item) in items.enumerated() where i != 8 {
            let mark = item.contains("[x]") ? "[x]" : "[ ]"
            XCTAssertFalse(drawn.contains(item.components(separatedBy: "\n").last!), item)
            XCTAssertEqual(try self.text("1").components(separatedBy: "\n\n<!-- -->\n\n")[i].trimmingCharacters(in: ["x", "\n"]),
                           item.replacingOccurrences(of: mark, with: mark == "[x]" ? "[ ]" : "[x]"), item)
        }
        XCTAssertEqual(try self.text("2"), text)
        XCTAssertEqual(try json("2.ui")["canUndo"] as? Bool, false, "one step for each")
    }

    // 14: a click on a box inside the selection. `- [ ]` is changed by the command of znotes, the others by an edit.
    func testCheckBoxInsideTheSelection() throws {
        for (i, marker) in ["- ", "1. ", "> - "].enumerated() {
            let lines = (0..<80).map { "\(marker)[ ] item **\($0)**" }.joined(separator: "\n")
            let text = "one\n\n" + lines + "\n\nend"
            let length = (text as NSString).length, box = at("[ ] item **40**", text), other = at("[ ] item **46**", text)
            let small = [at("item **39**", text), 60], large = [1, length - 2]
            var steps: [[String: Any]] = [open(try file("\(i).md", text)), command("mode-wysiwyg"), formatted]
            for (n, selection) in [small, large].enumerated() {
                steps += [select(selection[0], selection[1]), ["op": "scroll-text", "range": [at("**35**", text), 0]], ["op": "scroll-by", "size": 7]]
                steps += [pause(200), ui("\(i)-\(n)-before"), ["op": "click", "range": [box]], formatted, pause(200), ui("\(i)-\(n)-after")]
                steps += [action("undo"), formatted, ui("\(i)-\(n)-undone")]
            }
            // Several cursors stay too: what is typed goes to both places. Their own lines show the source, so the box is elsewhere.
            let block = [44, 0, 45, 0]
            steps += [["op": "block", "range": block], ["op": "click", "range": [other]], formatted, type("z"), ui("\(i)-block")]
            try launch(steps)
            for (n, selection) in [small, large].enumerated() {
                let before = "\(i)-\(n)-before", after = "\(i)-\(n)-after"
                XCTAssertEqual(try self.text(after), (text as NSString).replacingCharacters(in: NSRange(location: box, length: 3), with: "[x]"), marker)
                XCTAssertEqual(try json(after + ".ui")["selection"] as? [Int], selection, "\(marker), \(n)")
                XCTAssertEqual(try visible(after), try visible(before), "\(marker), \(n)")
                XCTAssertEqual(try self.text("\(i)-\(n)-undone"), text, marker)
            }
            let typed = try self.text("\(i)-block").components(separatedBy: "\n")
            XCTAssertEqual(typed.indices.filter { typed[$0].hasPrefix("z") }, [44, 45], marker)
            XCTAssertTrue(typed[48].contains("[x] item **46**"), marker)
        }
    }

    // FR-C9: a file that grew over the limit in the other window while the plugin was off.
    func testLargeDocumentInAnotherWindow() throws {
        let big = try file("big.txt", String(repeating: "- **item** of a list\n", count: 100_000)) // 2.1M
        func on(_ window: Int, _ step: [String: Any]) -> [String: Any] { step.merging(["window": window]) { $1 } }
        var steps: [[String: Any]] = [on(0, open(try file("a.md", "x\n\n**a**"))), on(0, command("mode-wysiwyg"))]
        steps += [["op": "action", "name": "newWindow:"], pause(300), on(1, open(try file("b.md", "x\n\n**b**"))), pause(300)]
        steps += [["op": "disablePlugin", "name": id], on(0, ["op": "replace-all", "path": big.path]), pause(300)]
        steps += [["op": "enablePlugin", "name": id], on(0, state("\"mode\":\"source\"")), on(1, formatted), pause(200), on(0, ui("a")), on(0, md("a")), on(1, ui("b"))]
        try launch(steps)
        XCTAssertEqual(try json("a.md")["mode"] as? String, "source")
        let titles = try XCTUnwrap(json("a.ui")["toolbar"] as? [[String: Any]]).compactMap { $0["title"] as? String }
        XCTAssertTrue(titles.contains { $0.contains("2 млн") }, "\(titles)")
        XCTAssertEqual(try shown("b"), "x\n\nb")
    }

    // 14, AC-15…AC-21 of the lists, FR-W10: every key does to a list the same as in the source.
    func testListsAsInTheSource() throws {
        let text = "1. a\n2. b\n3. c\n\n- [x] milk\n- [ ] **bread**\n\n9. nine\n   - deep\n10. ten\n\n- one\n- two\n"
        func end(_ part: String) -> [String: Any] { select(at(part, text) + (part as NSString).length) }
        let enter = key("insertNewline"), tab = key("insertTab"), backTab = key("insertBacktab"), back = key("deleteBackward")
        let cases: [(String, [[String: Any]])] = [
            ("enter", [end("1. a"), enter, type("new")]),
            ("enter in a check list", [end("- [x] mi"), enter]),
            ("enter after a mark", [end("- [ ] **bread**"), enter, type("*i*"), enter]),
            ("enter in an empty item", [end("- two"), enter, enter]),
            ("enter in an empty nested item", [end("   - deep"), enter, enter]),
            ("tab", [select(at("2. b", text) + 3), tab]),
            ("tab and back", [select(at("2. b", text) + 3), tab, backTab]),
            ("tab on several lines", [select(at("2. b", text), 9), tab]),
            ("backspace", [select(at("**bread", text)), back]),
            ("soft enter", [end("10. te"), key("insertLineBreak")]),
            ("numbers after the end", [end("9. nine"), enter, type("x")]),
            ("list by the button", [select(0, 4), action("toggleBulletedList")]),
            ("check list by the button", [select(at("- one", text), 11), action("toggleChecklist")]),
        ]
        var results: [String: [String]] = [:]
        for mode in ["source", "wysiwyg"] {
            var steps: [[String: Any]] = [open(try file(mode + ".md", text)), command("mode-" + mode)]
            for (i, c) in cases.enumerated() {
                if mode == "wysiwyg" { steps.append(formatted) }
                steps += c.1
                steps.append(ui("\(mode)-\(i)"))
                // Back to the beginning for the next one.
                steps.append(["op": "replace-all", "path": try file("original", text).path])
            }
            try launch(steps)
            results[mode] = try cases.indices.map { try self.text("\(mode)-\($0)") + "|\(try json("\(mode)-\($0).ui")["selection"] ?? "")" }
        }
        for (i, c) in cases.enumerated() {
            XCTAssertEqual(results["wysiwyg"]?[i], results["source"]?[i], c.0)
            if c.0 != "tab and back" { XCTAssertFalse(results["wysiwyg"]?[i].hasPrefix(text + "|") ?? true, "nothing happened: \(c.0)") }
        }
    }

    // AC-W10, FR-W21: columns of a block are those of the source.
    func testTypingInABlock() throws {
        let text = "abcdefgh\nab**cd**efgh\nabcdefgh\n"
        for mode in ["source", "wysiwyg"] {
            var steps: [[String: Any]] = [open(try file(mode + ".md", text)), command("mode-" + mode)]
            if mode == "wysiwyg" { steps.append(formatted) }
            steps += [["op": "block", "range": [0, 5, 2, 5]], type("x"), ui(mode)]
            try launch(steps)
        }
        XCTAssertEqual(try self.text("wysiwyg"), "abcdexfgh\nab**cxd**efgh\nabcdexfgh\n")
        XCTAssertEqual(try self.text("wysiwyg"), try self.text("source"))
    }

    // 3, FR-S12, FR-W8: everything of this mode without the mouse. ⇧⌘M goes round; commands are in the menu.
    func testKeyboard() throws {
        let next: [String: Any] = ["op": "key", "name": "shift+cmd+m"]
        try launch([open(try file("a.md", "x\n\n**b**")), next, md("1"), next, formatted, md("2"), ui("2"), next, md("3")])
        XCTAssertEqual(try (1...3).map { try json("\($0).md")["mode"] as? String }, ["split", "wysiwyg", "source"])
        let menu = try XCTUnwrap(json("2.ui")["menu"] as? [[String: Any]])
        func item(_ title: String, _ items: [[String: Any]]) -> [String: Any]? {
            items.lazy.compactMap { $0["title"] as? String == title ? $0 : item(title, $0["items"] as? [[String: Any]] ?? []) }.first
        }
        for title in ["WYSIWYG", "Открыть ссылку", "Загрузить картинки", "Обновить рендер", "Следующий режим"] {
            XCTAssertEqual(try XCTUnwrap(item(title, menu), title)["enabled"] as? Bool, true, title)
        }
    }

    // MARK: Links

    // 15, FR-W8, FR-S15: "Open Link" does with every kind of link what the preview does.
    func testLinks() throws {
        let long = (0..<250).map { "## Section \($0)\n\ntext\n\n" }.joined()
        try FileManager.default.createDirectory(atPath: path("Tool.app/Contents"), withIntermediateDirectories: true)
        _ = try file("notes.txt", "x")
        let other = try file("другой.md", long)
        let links = ["https://a.example/x", "mailto:a@b.c", "Tool.app", "notes.txt", "javascript:alert(1)", "x-other:y", "none.md", "#none",
                     "#section-200", "%D0%B4%D1%80%D1%83%D0%B3%D0%BE%D0%B9.md#section-120"]
        let text = links.enumerated().map { "**x** [l\($0.offset)](<\($0.element)>) y" }.joined(separator: "\n") + "\n\n" + long
        func go(_ n: Int) -> [[String: Any]] { [select(at("[l\(n)]", text) + 2), command("open-link"), pause(150)] }
        // Step by step: Swift 6.1 cannot check the types of one long sum in time.
        var steps: [[String: Any]] = [open(try file("a.md", text)), command("mode-wysiwyg"), formatted]
        for n in 0..<6 { steps += go(n) }
        steps += [md("opened"), ui("opened")]
        // A click only puts the caret; so does one on the text around.
        let link: Int = at("[l0]", text) + 2, around: Int = at(" y\n", text) + 2
        steps += [select(0), ["op": "click", "range": [link]], pause(200), md("clicked"), ui("clicked")]
        steps += [select(around), command("open-link"), pause(200), ui("no-link")]
        steps += go(6)
        steps.append(ui("no-file"))
        steps += go(7)
        steps.append(ui("no-heading"))
        steps += go(8)
        steps += [pause(300), ui("heading")]
        steps += go(9)
        steps += [pause(500), ui("other")]
        try launch(steps)
        let opened = ["https://a.example/x", "mailto:a@b.c", "reveal \(path("Tool.app"))", "reveal \(path("notes.txt"))"]
        XCTAssertEqual(try json("opened.md")["opened"] as? [String], opened)
        XCTAssertEqual(try json("clicked.md")["opened"] as? [String], opened, "a click opens nothing")
        XCTAssertEqual((try json("clicked.ui")["selection"] as? [Int])?[1], 0)
        XCTAssertTrue(try shown("clicked").contains("**x** [l0](<https://a.example/x>)"), "the caret is in the line")
        let note = { (s: String) in
            try XCTUnwrap(self.json(s + ".ui")["toolbar"] as? [[String: Any]]).first { $0["id"] as? String == "note" }?["title"] as? String
        }
        XCTAssertEqual(try note("no-link"), "Курсор стоит не на ссылке")
        XCTAssertEqual(try note("no-file"), "Файл не найден: none.md")
        XCTAssertEqual(try note("no-heading"), "Раздел не найден: none")
        XCTAssertTrue(try visible("heading").contains(at("## Section 200\n", text)))
        XCTAssertEqual(try self.text("other"), try String(contentsOf: other, encoding: .utf8))
        XCTAssertTrue(try visible("other").contains(at("## Section 120\n", long)))
    }

    // IVZH-284: "Open Link" goes from a footnote to its text and back to the first reference.
    func testFootnotes() throws {
        let long = { (from: Int) in (from..<from + 80).map { "## Section \($0)\n\ntext\n\n" }.joined() }
        let text = "[own](#id)\n\n" + long(0) + "first[^имя]\n\n" + long(80) + "[^имя]: note\n\n" + long(160) + "second[^имя]\n\n## Named {#id}\n\n" + long(240)
        let places = ["first": at("first[", text), "note": at("[^имя]: note", text), "second": at("second[", text), "named": at("## Named", text)]
        func go(_ from: Int, _ name: String) -> [[String: Any]] { [select(from), command("open-link"), pause(400), ui(name)] }
        var steps: [[String: Any]] = [open(try file("a.md", text)), command("mode-wysiwyg"), formatted, ui("start")]
        steps += go(try XCTUnwrap(places["second"]) + 9, "note")
        steps += go(try XCTUnwrap(places["note"]) + 3, "first")
        steps += go(1, "named")
        try launch(steps)
        for name in ["note", "first", "named"] {
            XCTAssertTrue(try visible(name).contains(try XCTUnwrap(places[name])), name)
        }
        XCTAssertEqual(try self.text("named"), text)
    }

    // IVZH-284: opening, every mode, the cursor in every place and saving leave each byte of a CRLF file as it was.
    func testFootnotesLeaveTheFileAsItIs() throws {
        let text = "a[^1] [^имя]\r\n\r\n[^1]: b\r\n\r\n    - [ ] c\r\n[^имя]:\td\r\n\r\n# H {#id} #\r\n\r\nS {#s}\r\n===\r\n"
        let a = try file("a.md", text)
        var steps: [[String: Any]] = [open(a), command("mode-split"), command("mode-wysiwyg"), formatted]
        for i in 0...text.utf16.count { steps.append(select(i)) }
        steps += [ui("walked"), ["op": "save"], command("mode-source"), ["op": "save"], pause(200)]
        try launch(steps)
        XCTAssertEqual(try self.text("walked"), text)
        XCTAssertEqual(try Data(contentsOf: a), Data(text.utf8))
    }

    // IVZH-285: the names of alerts are in the language of znotes on the page and in the text.
    func testAlertsInEveryLanguage() throws {
        let folder = root.appendingPathComponent("plugins")
        try FileManager.default.copyItem(at: dist(), to: folder)
        for name in ["lang-es", "lang-pt-br", "lang-pt-pt"] {
            try FileManager.default.copyItem(at: packageRoot.appendingPathComponent("plugins/\(name)"), to: folder.appendingPathComponent(name))
        }
        let a = try file("a.md", "one\n\n" + ["NOTE", "tip", "Important", "WARNING", "CAUTION"].map { "> [!\($0)]\n> text\n\n" }.joined() + "> [!NOTE] Own\n> text\n")
        let names = ["ru": ["Примечание", "Совет", "Важно", "Предупреждение", "Осторожно"], "en": ["Note", "Tip", "Important", "Warning", "Caution"],
                     "es": ["Nota", "Consejo", "Importante", "Advertencia", "Precaución"], "pt-BR": ["Nota", "Dica", "Importante", "Aviso", "Cuidado"],
                     "pt-PT": ["Nota", "Sugestão", "Importante", "Aviso", "Cuidado"]]
        let titles = "[...document.querySelectorAll('.alert-title')].map(t => t.textContent).join()"
        for (language, want) in names {
            try launch([open(a), command("mode-split"), until("document.querySelectorAll('.alert-title').length", "6"), eval(titles, "titles"),
                        command("mode-wysiwyg"), formatted, ui("text")],
                       env: ["ZNOTES_LANG": language, "ZNOTES_BUILTIN_PLUGINS_DIR": folder.path])
            XCTAssertEqual(try value("titles"), "\"\((want + ["Own"]).joined(separator: ","))\"", language)
            XCTAssertEqual(try json("text.ui")["widgetTexts"] as? [String], want, language)
            for name in ["titles.js", "text.ui"] { try FileManager.default.removeItem(atPath: path(name)) }
        }
    }

    // IVZH-285: opening, every mode, the cursor in every place and saving leave each byte of a CRLF file as it was.
    func testAlertsLeaveTheFileAsItIs() throws {
        let text = "a\r\n\r\n> [!NOTE]\r\n> b\r\n\r\n>[!tip]  Own \r\n>\r\n>  - [ ] c\r\n\r\n- > [!CAUTION]\r\n  > > d"
        let a = try file("a.md", text)
        var steps: [[String: Any]] = [open(a), command("mode-split"), command("mode-wysiwyg"), formatted]
        for i in 0...text.utf16.count { steps.append(select(i)) }
        steps += [ui("walked"), ["op": "save"], command("mode-source"), ["op": "save"], pause(200)]
        try launch(steps)
        XCTAssertEqual(try self.text("walked"), text)
        XCTAssertEqual(try json("walked.ui")["dirty"] as? Bool, false)
        XCTAssertEqual(try Data(contentsOf: a), Data(text.utf8))
    }

    // MARK: Images

    // 16, AC-S4, FR-S13: paths from the folder of the file; a frame with the text and the path instead of what cannot be shown.
    func testLocalImages() throws {
        let folder = "Мои заметки/"
        _ = try png(folder + "img/a.png", 200, 100)
        _ = try png("b c.jpg", 60, 30)
        _ = try file(folder + "схема.svg", "<svg xmlns='http://www.w3.org/2000/svg' width='80' height='40'><rect width='80' height='40'/></svg>")
        _ = try file(folder + "text.png", "not an image")
        let text = "x\n\n![alt a](img/a.png)\n\n![b](../b%20c.jpg)\n\n![c](схема.svg)\n\n![t](text.png)\n"
        try launch([open(try file(folder + "a.md", text)), command("mode-wysiwyg"), formatted, state("\"img/a.png\":\"image (200"),
                    state("\"../b%20c.jpg\":\"image (60.0, 30.0)"), state("\"схема.svg\":\"image (80.0, 40.0)"), state("\"text.png\":\"frame"), ui("shown"),
                    ["op": "delete-file", "path": path(folder + "img/a.png")], command("refresh"), state("\"img/a.png\":\"frame"),
                    // "Refresh" reads every file again, and the others may come after the missing one.
                    state("\"../b%20c.jpg\":\"image (60.0, 30.0)"), md("deleted"),
                    select(at("img/a", text)), ui("source")])
        XCTAssertFalse(try shown("shown").contains("!["))
        XCTAssertTrue(try XCTUnwrap(images("deleted")["img/a.png"]).contains("alt a"))
        XCTAssertTrue(try XCTUnwrap(images("deleted")["img/a.png"]).contains("img/a.png"))
        XCTAssertTrue(try XCTUnwrap(images("deleted")["../b%20c.jpg"]).hasPrefix("image"))
        XCTAssertTrue(try shown("source").contains("![alt a](img/a.png)"))
    }

    // 16, AC-S5, FR-S14.
    func testImagesOfAnUnnamedTab() throws {
        _ = try png("img/a.png", 200, 100)
        try FileManager.default.createDirectory(atPath: path("other"), withIntermediateDirectories: true)
        try launch([["op": "new"], ["op": "attachPlugin", "name": id], command("mode-wysiwyg"),
                    type("![x](img/a.png)\n\n"), state("Сохраните файл, чтобы увидеть картинку"),
                    ["op": "save-as", "path": path("a.md")], state("\"img/a.png\":\"image (200"), md("saved"),
                    ["op": "save-as", "path": path("other/a.md")], state("\"img/a.png\":\"frame"),
                    ["op": "save-as", "path": path("b.md")], state("\"img/a.png\":\"image (200")])
        XCTAssertEqual(try json("saved.md")["mode"] as? String, "wysiwyg")
    }

    // 18, AC-S6, NFR-4: no request before "Load"; the permission is for the tab in both modes, until it is closed or znotes quits.
    func testImagesFromTheWeb() throws {
        let server = try CountingServer(answer: png("", 200, 100))
        let u = "http://127.0.0.1:\(server.port)"
        let a = try file("a.md", "file a\n\n![one](\(u)/1.png)\n\n![two](\(u)/2.png)\n"), b = try file("b.md", "file b\n\n![b](\(u)/b.png)\n")
        let frames = { (n: Int) in self.until("document.querySelectorAll('.img button').length", "\(n)") }
        try launch([open(b), command("mode-wysiwyg"), state("b.png\":\"frame+"), open(a),
                    // The page of the split is there already when the permission comes.
                    command("mode-split"), frames(2), command("mode-wysiwyg"), state("1.png\":\"frame+"), state("2.png\":\"frame+"),
                    pause(500), md("before"), ["op": "mark", "path": path("load")], command("test-press-load"),
                    state("1.png\":\"image (200"), state("2.png\":\"image (200"),
                    // The permission is for the split of this tab too.
                    command("mode-split"), until("document.querySelectorAll('.pic img').length", "2"),
                    ["op": "select-tab", "index": 0], pause(300), md("other"), ["op": "select-tab", "index": 1], command("mode-wysiwyg"),
                    state("1.png\":\"image (200"), action("closeTab"), pause(200), ["op": "mark", "path": path("closed")],
                    action("reopenClosedTab"), state("1.png\":\"frame+"), pause(300)])
        XCTAssertTrue(try XCTUnwrap(images("other")["\(u)/b.png"]).hasPrefix("frame+"), "only the images of the tab")
        try launch([state("1.png\":\"frame+"), pause(500), command("mode-split"), frames(2), pause(300)])
        // The command, and from the split to this mode.
        let last = server.paths.count
        try launch([frames(2), command("load-images"), until("document.querySelectorAll('.pic img').length", "2"),
                    command("mode-wysiwyg"), state("1.png\":\"image (200"), state("2.png\":\"image (200")])
        XCTAssertGreaterThan(server.paths.count, last)
        let load = try XCTUnwrap(Double(String(contentsOfFile: path("load"), encoding: .utf8)))
        let closed = try XCTUnwrap(Double(String(contentsOfFile: path("closed"), encoding: .utf8)))
        let times = Array(server.times.prefix(last))
        _ = server.stop()
        XCTAssertEqual(times.filter { $0 < load || $0 > closed }, [], "requests without the permission")
        XCTAssertFalse(server.paths.contains("/b.png"))
    }

    // 19: answers that never end, are too large, lead elsewhere or have links of their own.
    func testHostileImages() throws {
        let huge = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 20_000, pixelsHigh: 20_000, bitsPerSample: 1, samplesPerPixel: 1,
                                                  hasAlpha: false, isPlanar: false, colorSpaceName: .deviceWhite, bytesPerRow: 0, bitsPerPixel: 0)?
            .representation(using: .png, properties: [:]))
        let secret = path("secret.png")
        _ = try png("secret.png", 50, 50)
        let other = try CountingServer(answer: png("", 10, 10))
        let o = "http://127.0.0.1:\(other.port)"
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="80" height="40"><style>@import url(\(o)/s.css);</style>
        <image xlink:href="\(o)/i.png" width="10" height="10"/><image href="file://\(secret)" width="10" height="10"/><rect width="80" height="40"/></svg>
        """
        let server = try CountingServer(endless: ["/endless"], reply: { path in
            switch path {
            case "/endless": return Data("HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n\r\n".utf8)
            case "/huge.png": return CountingServer.reply(huge)
            case "/file": return CountingServer.reply(Data(), status: "302 Found", headers: "Location: file://\(secret)\r\n")
            case "/loop": return CountingServer.reply(Data(), status: "302 Found", headers: "Location: /loop\r\n")
            case "/a.svg": return CountingServer.reply(Data(svg.utf8), type: "image/svg+xml")
            default: return CountingServer.reply(Data(), status: "404 Not Found")
            }
        })
        let u = "http://127.0.0.1:\(server.port)", names = ["endless", "huge.png", "file", "loop", "none", "a.svg"]
        let text = "x\n\n" + names.map { "![\($0)](\(u)/\($0))\n\n" }.joined() + "![](http://[::1/bad)\n\n" // the last one is no address
        var steps: [[String: Any]] = [open(try file("a.md", text)), command("mode-wysiwyg"), state("a.svg\":\"frame+"),
                                      ["op": "measure-main-latency-start"], command("load-images"),
                                      state("a.svg\":\"image (80.0, 40.0)", timeout: 40)]
        for name in names.dropLast() + ["bad"] { steps.append(state("\(name)\":\"frame ", timeout: 40)) }
        steps += [["op": "measure-main-latency-stop"], ["op": "find-dump", "path": path("latency")], md("s"), ui("s"), ["op": "dump", "path": path("dump")]]
        // A runner can hold the main thread up for a moment, whatever znotes does. What znotes does comes again in every launch.
        var longest: [Double] = []
        repeat {
            try launch(steps)
            longest.append(try XCTUnwrap(json("latency")["mainLatencyLongestTurnMs"] as? Double))
        } while longest.min()! >= 100 && longest.count < 3
        if longest.count > 1 { print("znotes e2e: hostile images, longest turn of the main thread in every launch: \(longest.map { Int($0) }) ms") }
        XCTAssertEqual(try json("dump")["spellChecker"] as? Bool, false, "macOS makes it on the main thread, and nothing is checked here")
        XCTAssertEqual(other.stop(), 0, "an image asks for nothing")
        _ = server.stop()
        XCTAssertLessThan(try XCTUnwrap(longest.min()), 100, "in every launch: \(longest)")
        XCTAssertEqual(try json("s.ui")["notifications"] as? [String], [])
    }

    // 20: the tab, the mode or the plugin goes away while images are read, loaded and decoded.
    func testClosingWhileImagesLoad() throws {
        let server = try CountingServer(answer: png("", 100, 100), delay: 3)
        let noise = try png("", 2000, 2000, noise: true) // 16 MB
        try FileManager.default.createDirectory(atPath: path("img"), withIntermediateDirectories: true)
        for i in 0..<10 { try noise.write(to: root.appendingPathComponent("img/\(i).png")) }
        let local = "x\n\n" + (0..<10).map { "![](img/\($0).png)" }.joined(separator: "\n\n")
        let web = "x\n\n" + (0..<10).map { "![](http://127.0.0.1:\(server.port)/\($0).png)" }.joined(separator: "\n\n")
        let a = try file("a.md", local), b = try file("b.md", web), waits = state("\"waiting")
        let close = action("closeTab"), off: [String: Any] = ["op": "disablePlugin", "name": id], on: [String: Any] = ["op": "enablePlugin", "name": id]
        try launch([open(try file("c.md", "last")), command("mode-wysiwyg"),
                    open(a), waits, md("local"), close, open(a), waits, command("refresh"), command("refresh"), command("mode-source"), pause(300), close,
                    open(b), command("mode-wysiwyg"), state("frame+"), command("load-images"), waits, md("web"), close,
                    // The pauses: images that come now are nobody's, which must not end znotes.
                    open(b), state("frame+"), command("load-images"), waits, off, pause(1500), on, pause(200),
                    open(a), waits, off, pause(1500), on, pause(200), state("img/0.png\":\"image", timeout: 20), ui("s"), md("s")])
        XCTAssertEqual(try json("s.ui")["notifications"] as? [String], [])
        XCTAssertEqual(try json("s.ui")["text"] as? String, local)
        _ = server.stop()
    }

    /// An SVG that takes much memory to draw: every group is ten of the one before. In <defs> they would not be drawn.
    private func groups(_ levels: Int) -> String {
        let more = (1...levels).map { "<g id='a\($0)'>" + String(repeating: "<use href='#a\($0 - 1)'/>", count: 10) + "</g>" }.joined()
        return "<svg xmlns='http://www.w3.org/2000/svg' width='40' height='20'><g id='a0'><rect width='40' height='20' fill-opacity='.1'/></g>\(more)</svg>"
    }

    /// An SVG that takes much time to draw: large areas one over another.
    private let layers = "<svg xmlns='http://www.w3.org/2000/svg' width='2000' height='2000'>"
        + String(repeating: "<path d='M0 0H2000V2000H0Z' fill='#00f' fill-opacity='.01'/>", count: 100_000) + "</svg>"
    private let program = "znotes-markdown-image"
    /// Scrolls to an image and waits until it is loaded. There has to be enough text below it: at the end of the text it is
    /// not at the top, and those above it are loaded too, become larger and move it off the screen.
    private func see(_ name: String, in text: String) -> [[String: Any]] {
        [["op": "scroll-text", "range": [at("![](\(name))", text), 0]], state("\"\(name)\":\"image (", timeout: 20)]
    }

    // Images that take long: at most two processes at once and no work in znotes itself; none is left when the tab is closed.
    func testHeavyImages() throws {
        _ = try file("x.svg", groups(8))
        _ = try file("y.svg", layers)
        let text = "x\n\n" + (1...40).map { "![](\($0 % 3 == 1 ? "y" : "x").svg?\($0))" }.joined(separator: "\n\n")
        struct Sample { var time: Double, processes: Int, threads: Int, work: Double }
        func isEnough(_ s: [Sample]) -> Bool { s.count > 20 && s[s.count - 1].time - s[0].time > 3 }
        var samples: [Sample] = [], after: [Sample] = [], closed: Double?
        let last = try file("b.md", "last"), enough = "counted enough"
        // The pause: the processes and the work of znotes are measured while the images are decoded. Then the test waits until an
        // image is given up, which takes longer on a slow machine, and closes the tab while others are still decoded. After that
        // znotes runs until the processes are counted often enough, however slow the machine is: then the test changes the file of
        // the other tab, and znotes reloads it.
        try launch([open(last), open(try file("a.md", text)), command("mode-wysiwyg"), state("\"waiting"), pause(6000), state("\"frame ", timeout: 60), md("s"),
                    action("closeTab"), ["op": "mark", "path": path("closed")],
                    ["op": "text-wait", "text": enough, "timeout": 60], ui("s")], env: ["ZNOTES_TEST_ALERT_ANSWER": "changedOnDisk=second"], during: { pid in
            let sample = Sample(time: Date().timeIntervalSince1970, processes: ProcessInspector.children(of: pid, named: self.program).count,
                                threads: ProcessInspector.threads(of: pid).filter { $0 == "znotes-md-decoder" }.count, work: ProcessInspector.work(of: pid))
            samples.append(sample)
            closed = closed ?? (try? String(contentsOfFile: self.path("closed"), encoding: .utf8)).flatMap(Double.init)
            // A second for the processes to end.
            guard let closed, sample.time > closed + 1, !isEnough(after) else { return }
            after.append(sample)
            if isEnough(after) { try? enough.write(to: last, atomically: true, encoding: .utf8) }
        })
        let end = try XCTUnwrap(closed), before = samples.filter { $0.time < end }
        XCTAssertEqual(before.map(\.processes).max(), 2)
        XCTAssertEqual(samples.map(\.threads).max(), 0, "threads that decode")
        let working = before.filter { $0.processes > 0 }
        XCTAssertLessThan(try XCTUnwrap(working.last).work - XCTUnwrap(working.first).work, 2, "seconds of work in znotes while others decode")
        XCTAssertGreaterThan(before.suffix(20).map(\.processes).max() ?? 0, 0, "closed in the middle of the work")
        XCTAssertTrue(isEnough(after), "counted \(after.count) times")
        XCTAssertEqual(after.map(\.processes).max(), 0)
        XCTAssertLessThan(try XCTUnwrap(after.last).work - XCTUnwrap(after.first).work, 1, "seconds of work after the tab is closed")
        XCTAssertTrue(try images("s").values.contains { $0.hasPrefix("frame ") }, "given up")
        XCTAssertEqual(try json("s.ui")["notifications"] as? [String], [])
    }

    // znotes is killed while images are decoded: their processes end too.
    func testKilledWhileImagesAreDecoded() throws {
        _ = try file("y.svg", layers)
        var processes: [pid_t] = []
        try launch([open(try file("a.md", "x\n\n![](y.svg?1)\n\n![](y.svg?2)")), command("mode-wysiwyg"), state("\"waiting"), pause(1000),
                    ["op": "mark", "path": path("now")], pause(60_000) /* killed meanwhile */], killWhen: "now",
                   during: { processes = ProcessInspector.children(of: $0, named: self.program) })
        XCTAssertEqual(processes.count, 2)
        let deadline = Date().addingTimeInterval(10)
        var left: [pid_t] { processes.filter { ProcessInspector.name(of: $0) == program } }
        while !left.isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(left, [])
    }

    /// The longest turn that comes again in every launch, at the same step or within an image of it (two steps): a turn can begin
    /// a little earlier or later. What znotes does comes again. A runner stops the whole machine at any moment, and there
    /// a turn that only happens to be there gets long.
    private func longestRepeatedTurn(_ launches: [[Double]]) -> Double {
        let around = launches.map { turns in turns.indices.map { turns[max(0, $0 - 2)...min(turns.count - 1, $0 + 2)].max()! } }
        let steps = around.map(\.count).max() ?? 0
        // A step that a launch does not have says nothing against the others.
        return (0..<steps).map { step in around.compactMap { $0.indices.contains(step) ? $0[step] : nil }.min()! }.max() ?? 0
    }

    func testOnlyALongTurnThatComesAgainCounts() {
        let quiet = [Double](repeating: 5, count: 20)
        func long(_ steps: Int...) -> [Double] { steps.reduce(into: quiet) { $0[$1] = 150 } }
        XCTAssertEqual(longestRepeatedTurn([long(3)]), 150)
        XCTAssertEqual(longestRepeatedTurn([long(3), quiet]), 5)
        XCTAssertEqual(longestRepeatedTurn([long(3, 9), long(15), long(0, 19)]), 5, "somewhere else every time")
        XCTAssertEqual(longestRepeatedTurn([long(3, 9), long(9, 15), long(1, 10)]), 150, "nearly the same place")
        XCTAssertEqual(longestRepeatedTurn([long(19), Array(quiet.dropLast(3))]), 150, "a step that is missing")
    }

    // Images much higher than the window take no more memory than they need on the screen, and the window does not wait for them.
    func testHighImages() throws {
        _ = try file("x.svg", "<svg xmlns='http://www.w3.org/2000/svg' width='800' height='31000'><rect width='800' height='31000' fill='#0a0'/></svg>")
        _ = try png("x.png", 1600, 60_000)
        let count = 40
        var peak: [String: Double] = [:]
        for name in ["none", "x.svg", "x.png"] {
            let text = "x\n\n" + (1...count).map { name == "none" ? "text" : "![](\(name)?\($0))" }.joined(separator: "\n\n") + "\n\nend"
            var steps: [[String: Any]] = [open(try file(name + ".md", text)), command("mode-wysiwyg"), formatted, ["op": "measure-main-latency-start"]]
            for i in 1...count where name != "none" { steps += see("\(name)?\(i)", in: text) }
            steps += [["op": "measure-main-latency-stop"], ["op": "find-dump", "path": path("latency")], ["op": "memory", "path": path("memory")], md(name)]
            var turns: [[Double]] = []
            repeat {
                try launch(steps)
                turns.append(try XCTUnwrap(json("latency")["mainLatencyLongestTurnsOfStepsMs"] as? [Double]))
            } while longestRepeatedTurn(turns) >= 100 && turns.count < 3
            let longest = turns.map { Int($0.max() ?? 0) }
            if turns.count > 1 { print("znotes e2e: high images, \(name), longest turn of the main thread in every launch: \(longest) ms") }
            peak[name] = try XCTUnwrap(Double(String(contentsOfFile: path("memory"), encoding: .utf8)))
            XCTAssertLessThan(longestRepeatedTurn(turns), 100, "ms, \(name); in every launch: \(longest)")
            guard name != "none" else { continue }
            XCTAssertEqual(try images(name).values.filter { $0.hasPrefix("image (") }.count, count, name)
            XCTAssertLessThan(try XCTUnwrap(peak[name]) - XCTUnwrap(peak["none"]), 200, "MB, \(name): \(peak)")
        }
    }

    // What waits for its turn is loaded when it is on the screen again: after scrolling, in another tab and in another window.
    func testImagesAreLoadedWhenSeen() throws {
        let noise = try png("", 1000, 1000, noise: true)
        try FileManager.default.createDirectory(atPath: path("img"), withIntermediateDirectories: true)
        for i in 0..<30 { try noise.write(to: root.appendingPathComponent("img/\(i).png")) }
        let text = "x\n\n" + (0..<30).map { "![](img/\($0).png)" }.joined(separator: "\n\n") + "\n\n" + String(repeating: "text\n\n", count: 60) + "end"
        let first = see("img/0.png", in: text), last = see("img/29.png", in: text)
        func on(_ window: Int, _ step: [String: Any]) -> [String: Any] { step.merging(["window": window]) { $1 } }
        var steps = [open(try file("a.md", text)), command("mode-wysiwyg"), state("img/0.png"), md("first")]
        // The first ones are loaded while the last one is on the screen: it does not move.
        steps += last + [pause(500), ui("last")] + first
        steps += [open(try file("b.md", text)), ["op": "select-tab", "index": 0], pause(100), ["op": "select-tab", "index": 1]] + first + last
        steps += [["op": "action", "name": "newWindow:"], pause(300), on(1, open(try file("c.md", text)))]
        steps += (first + last).map { on(1, $0) } + first.map { on(0, $0) } + [ui("s")]
        try launch(steps)
        XCTAssertNil(try images("first")["img/29.png"], "not on the screen yet")
        let place = (text as NSString).range(of: "![](img/29.png)"), top = try visible("last").location
        XCTAssertTrue(place.location <= top && top <= NSMaxRange(place), "the screen starts at \(top), not at \(place)")
        XCTAssertEqual(try json("s.ui")["notifications"] as? [String], [])
    }

    // Memory for images that are not on the screen has a limit. Those unloaded keep their places and come again without a question.
    func testImagesOffTheScreenAreUnloaded() throws {
        let count = 60, noise = try png("x.png", 1600, 900, noise: true)
        let server = try CountingServer(answer: noise)
        let urls = ["local": "x.png", "web": "http://127.0.0.1:\(server.port)/x.png"]
        var memory: [String: Double] = [:]
        for name in ["none", "local", "web"] {
            let url = urls[name]
            let text = "x\n\n" + (1...count).map { i in url.map { "![](\($0)?\(i))" } ?? "text" }.joined(separator: "\n\n") + "\n\nend"
            var steps: [[String: Any]] = [["op": "window-width", "size": 1300], ["op": "window-grow", "size": 300], open(try file(name + ".md", text)), command("mode-wysiwyg"), formatted]
            if let url {
                if name == "web" { steps += [state("frame+"), command("load-images")] }
                for i in 1...count { steps += see("\(url)?\(i)", in: text) }
                steps += [pause(300), md("end"), ui("end")] + see("\(url)?1", in: text) + [md("start")]
            }
            // Not the peak: at it some MB are on their way in or out, how many depends on the machine.
            try launch(steps + [pause(1000), ["op": "dump", "path": path(name + "-memory")]])
            memory[name] = try XCTUnwrap(json(name + "-memory")["footprintMB"] as? Double)
            guard let url else { continue }
            let end = try images("end"), start = try images("start"), pixels = try XCTUnwrap(json("end.md")["pixels"] as? [String: [Int]])
            let size = try XCTUnwrap(end["\(url)?\(count)"]).dropFirst("image ".count)
            let kept = (1...count).filter { end["\(url)?\($0)"] == "image \(size)" }, gone = (1...count).filter { end["\(url)?\($0)"] == "unloaded \(size)" }
            XCTAssertEqual(gone + kept, Array(1...count), "\(name): the first seen go first, and all have the same place: \(end)")
            XCTAssertFalse(gone.isEmpty, name)
            XCTAssertEqual(pixels.count, kept.count)
            // With the copy that the view has.
            let bytes = pixels.values.map { $0[0] * $0[1] * 4 * 2 }.reduce(0, +), one = bytes / max(1, kept.count)
            // As many as fit, and those on the screen: three at most.
            XCTAssertLessThanOrEqual(bytes, 128 << 20 + 3 * one, name)
            XCTAssertGreaterThan(bytes, 128 << 20 - one, name)
            XCTAssertEqual(start["\(url)?1"], "image \(size)", name)
        }
        _ = server.stop()
        for name in ["local", "web"] {
            XCTAssertLessThan(try XCTUnwrap(memory[name]) - XCTUnwrap(memory["none"]), name == "web" ? 400 : 250, "MB, \(name): \(memory)")
        }
    }

    // The limit is for all tabs together, and the memory is really free: views in the tabs behind are not drawn any more.
    func testImagesOfOtherTabsAreUnloaded() throws {
        let count = 20, tabs = 4
        _ = try png("x.png", 1600, 900, noise: true)
        let text = "x\n\n" + (1...count).map { "![](x.png?\($0))" }.joined(separator: "\n\n") + "\n\nend"
        var steps: [[String: Any]] = [["op": "window-width", "size": 1300], ["op": "window-grow", "size": 300]]
        for tab in 0..<tabs {
            steps += [open(try file("\(tab).md", text)), command("mode-wysiwyg"), formatted]
            for i in 1...count { steps += see("x.png?\(i)", in: text) }
            steps += [pause(500), ["op": "dump", "path": path("tabs-\(tab)")]]
        }
        // Back in the first tab, all of it is unloaded; what is on the screen is drawn again.
        steps += [["op": "select-tab", "index": 0], pause(100)] + see("x.png?1", in: text)
        steps += [pause(500), md("back"), ["op": "snapshot", "path": path("back.png")]]
        try launch(steps)
        let memory = try (0..<tabs).map { try XCTUnwrap(json("tabs-\($0)")["footprintMB"] as? Double) }
        XCTAssertLessThan(try XCTUnwrap(memory.last) - memory[0], 100, "MB after every tab: \(memory)")
        XCTAssertTrue(try XCTUnwrap(images("back")["x.png?1"]).hasPrefix("image ("))
        XCTAssertTrue(try images("back").values.contains { $0.hasPrefix("unloaded (") })
        let screen = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: root.appendingPathComponent("back.png"))))
        let middle = (0..<100).compactMap { screen.colorAt(x: screen.pixelsWide / 2 + $0, y: screen.pixelsHigh / 2)?.description }
        XCTAssertGreaterThan(Set(middle).count, 50, "the noise of the image is on the screen")
    }

    // MARK: Limits

    // 21: extreme nesting, also at the next launch.
    func testDeepNesting() throws {
        let line = try file("line.md", "x\n\n" + String(repeating: ">", count: 50_000) + " **bottom**\n\nafter **b**")
        let lines = try file("lines.md", "x\n\n" + (0..<100).map { _ in String(repeating: ">", count: 2_000) + " **deep**\n" }.joined() + "\nafter **b**")
        for (i, f) in [line, lines].enumerated() {
            try launch([open(f), command("mode-wysiwyg"), state("\"formatted\":true", timeout: 30), ["op": "scroll", "at": 1], pause(300), type("y"), pause(300)])
            try launch([state("\"formatted\":true", timeout: 30), ["op": "scroll", "at": 1], pause(300), ui("\(i)"), md("\(i)")])
            XCTAssertEqual(try json("\(i).md")["mode"] as? String, "wysiwyg", "not the source")
            XCTAssertEqual(try json("\(i).ui")["notifications"] as? [String], [])
        }
    }

    // 22, AC-C7, FR-C9: a document that grows over the limit goes to the source, with the reason in words. The choice of the user stays.
    func testPasteOverTheLimit() throws {
        let big = try file("big.txt", String(repeating: "- **item** of a list\n", count: 100_000)) // 2.1M
        try launch([open(try file("small.md", "x\n\n**b**")), command("mode-wysiwyg"), formatted, md("small"),
                    ["op": "replace-all", "path": big.path], state("\"mode\":\"source\""), pause(200), md("big"), ui("big")])
        XCTAssertEqual(try json("small.md")["mode"] as? String, "wysiwyg")
        try launch([state("\"mode\":\"source\""), pause(200), md("restored"), ui("restored")])
        for s in ["big", "restored"] {
            XCTAssertEqual(try json(s + ".md")["mode"] as? String, "source", s)
            XCTAssertEqual(try json(s + ".md")["last"] as? String, "wysiwyg", s)
            let titles = try XCTUnwrap(json(s + ".ui")["toolbar"] as? [[String: Any]]).compactMap { $0["title"] as? String }
            XCTAssertTrue(titles.contains { $0.contains("2 млн") }, "\(titles)")
            XCTAssertTrue(try shown(s).contains("**item**"))
        }
    }

    // 23: the text is on the screen at once, formatted a little later, and the main thread does not wait for the parser.
    func testLongPasteIsParsedInTheBackground() throws {
        let long = try file("long.txt", "x\n\n" + String(repeating: "- **item** of a list\n", count: 47_000)) // 1M
        try launch([open(try file("a.md", "x\n\n**b**")), command("mode-wysiwyg"), formatted, md("0"),
                    ["op": "replace-all", "path": long.path], md("1"), state("\"formatted\":true", timeout: 30), pause(200), md("2"), ui("2")])
        let parsed = try ["0", "1", "2"].map { try XCTUnwrap(json($0 + ".md")["parsed"] as? [Int]) }
        XCTAssertEqual(parsed[2][0], parsed[0][0], "nothing on the main thread")
        XCTAssertGreaterThan(parsed[2][1], parsed[0][1])
        XCTAssertEqual(try json("2.md")["mode"] as? String, "wysiwyg")
        XCTAssertFalse(try shown("2").contains("**"))
    }
}
