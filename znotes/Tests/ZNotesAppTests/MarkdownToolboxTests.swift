import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The toolbox of the Markdown plugin in a real editor. What every button does to every kind of text is tested in
/// `plugins/markdown/src/edits.rs`; windows, focus and shortcuts are in `MarkdownToolboxE2ETests`. Numbers in comments are
/// the criteria of the plan.
final class MarkdownToolboxTests: MarkdownEditorTestCase {
    private var toolbar: [PluginToolbarItem] { runtime.toolbarItems(for: doc) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
    }

    private func item(_ id: String, line: UInt = #line) throws -> PluginToolbarItem {
        try XCTUnwrap(toolbar.first { $0.id == id }, id, line: line)
    }

    /// The buttons know the text and the selection as they are now.
    private func ready() throws {
        runtime.selectionChanged(doc) // the window controller tells it
        try until { $0["toolbox"] as? Bool == true }
    }

    /// `¦` is the cursor, `‹` and `›` are the ends of the selection.
    private func read(_ marked: String) -> (text: String, selection: NSRange) {
        let s = marked as NSString
        let start = s.rangeOfCharacter(from: CharacterSet(charactersIn: "¦‹")).location
        let end = s.range(of: "›").location
        let text = marked.filter { !"¦‹›".contains($0) }
        return (text, NSRange(location: start, length: end == NSNotFound ? 0 : end - start - 1))
    }

    private var marked: String {
        let s = NSMutableString(string: tv.string), r = tv.selectedRange()
        if r.length == 0 { s.insert("¦", at: r.location) } else { s.insert("›", at: NSMaxRange(r)); s.insert("‹", at: r.location) }
        return s as String
    }

    private func show(_ text: String) throws {
        let (text, selection) = read(text)
        window?.close()
        try open(text)
        select(selection.location, selection.length)
        try ready()
    }

    /// Button, option of the list, command of the menu, its shortcut, the text before and after.
    private static let actions: [(id: String, option: Int?, command: String, key: String?, before: String, after: String)] = [
        ("heading", 0, "heading-0", "⌥⌘0", "## а¦", "а¦"),
        ("heading", 1, "heading-1", "⌥⌘1", "а¦", "# а¦"),
        ("heading", 2, "heading-2", "⌥⌘2", "# а¦", "## а¦"),
        ("heading", 3, "heading-3", "⌥⌘3", "а¦", "### а¦"),
        ("heading", 4, "heading-4", "⌥⌘4", "а¦", "#### а¦"),
        ("heading", 5, "heading-5", "⌥⌘5", "а¦", "##### а¦"),
        ("heading", 6, "heading-6", "⌥⌘6", "а¦", "###### а¦"),
        ("bold", nil, "bold", "⌘B", "‹слово › x", "**‹слово** › x"),
        ("italic", nil, "italic", "⌘I", "сл¦ово", "*сл¦ово*"),
        ("strikethrough", nil, "strikethrough", nil, "‹а›", "~~‹а›~~"),
        ("highlight", nil, "highlight", nil, "сл‹ово дру›гое", "==сл‹ово дру›гое=="),
        ("code", nil, "code", nil, "‹а›", "`‹а›`"),
        ("bulleted-list", nil, "bulleted-list", nil, "‹а\nб›", "‹- а\n- б›"),
        ("numbered-list", nil, "numbered-list", nil, "а¦", "1. а¦"),
        ("checklist", nil, "checklist", nil, "а¦", "- [ ] а¦"),
        ("quote", nil, "quote", nil, "‹а\n\nб›", "> ‹а\n>\n> б›"),
        ("code-block", nil, "code-block", nil, "‹а\nб›", "```\n‹а\nб›\n```"),
        ("rule", nil, "rule", nil, "а¦\n\nб", ""),
        ("link", nil, "link", "⌘K", "‹а› б", "[‹а›](http://a.example) б"),
        ("image", nil, "image", nil, "а ¦", ""),
    ]

    // 28, 29, FR-W12, FR-W13: a button, its command and its shortcut. The text is the same, one step of Undo brings the text
    // and the selection back.
    func testButtonsAndCommandsDoTheSame() throws {
        XCTAssertEqual(Set(Self.actions.map(\.id)).count, 14)
        for a in Self.actions {
            var results: [String] = []
            for byButton in [true, false] {
                try show(a.before)
                if byButton {
                    // As the button bar of the window does.
                    let bar = PluginToolbarView(frame: NSRect(x: 0, y: 0, width: 1200, height: 30))
                    bar.onRun = { [unowned self] item, option in
                        XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: option.map { "\(item.commandID):\($0)" } ?? item.commandID, doc: doc), ZnStatus(ZN_OK))
                    }
                    bar.update(toolbar)
                    let button = try XCTUnwrap(bar.button(a.id), a.id)
                    XCTAssertTrue(button.isEnabled, a.id)
                    if let option = a.option, let list = button as? NSPopUpButton {
                        list.selectItem(at: option)
                        list.sendAction(list.action, to: list.target)
                    } else {
                        button.performClick(nil)
                    }
                    settle()
                } else {
                    run(a.command)
                }
                if ["link", "image"].contains(a.id) {
                    XCTAssertFalse(doc.isDirty)
                    XCTAssertFalse(doc.undoManager.canUndo, "nothing has changed yet")
                    run("test-form:\(read(a.before).selection.length > 0 ? "а" : "")\nhttp://a.example")
                    run("test-form-press:0")
                }
                results.append(marked)
                XCTAssertNotEqual(tv.string, read(a.before).text, a.command)
                XCTAssertTrue(doc.undoManager.canUndo, a.command)
                doc.undoManager.undo()
                settle()
                XCTAssertEqual(marked, a.before, "\(a.command), undone")
                XCTAssertFalse(doc.undoManager.canUndo, "\(a.command): one step")
            }
            XCTAssertEqual(results[0], results[1], a.command)
            if !a.after.isEmpty { XCTAssertEqual(results[0], a.after, a.command) }
            let command = try XCTUnwrap(runtime.commands.commands(of: id).first { $0.id == a.command }, a.command)
            XCTAssertEqual(command.shortcut?.description, a.key, a.command)
        }
    }

    // 28: a tooltip with the shortcut and a label for VoiceOver.
    func testToolTipsAndLabels() throws {
        try show("а¦")
        let bar = PluginToolbarView(frame: NSRect(x: 0, y: 0, width: 1200, height: 30)), host = try XCTUnwrap(app.plugins)
        bar.shortcut = { host.shortcut(of: $0) }
        bar.update(toolbar)
        for a in Self.actions {
            let button = try XCTUnwrap(bar.button(a.id)), title = try item(a.id).title
            XCTAssertEqual(button.accessibilityLabel(), title)
            XCTAssertFalse(title.isEmpty)
            let tip = a.option != nil ? "\(title) (⌥⌘0…⌥⌘6)" : a.key.map { "\(title) (\($0))" } ?? title
            XCTAssertEqual(button.toolTip, tip)
            XCTAssertTrue(button.refusesFirstResponder, a.id)
        }
    }

    // 31: the buttons follow the cursor, the selection and the text.
    func testStateFollowsTheSelection() throws {
        func state() -> String {
            toolbar.filter { $0.kind != .separator && !["source", "split", "wysiwyg"].contains($0.id) }.compactMap { i in
                if !i.isEnabled { return "-" + i.id }
                if let o = i.selectedOption { return "\(o)" }
                return i.isOn ? "+" + i.id : nil
            }.joined(separator: " ")
        }
        try show("## **a** b\n\nc¦\n\n```\nk\n```")
        XCTAssertEqual(state(), "0")
        select(range("a").location)
        try ready()
        XCTAssertEqual(state(), "2 +bold")
        select(3, 7) // only a part is bold
        try ready()
        XCTAssertEqual(state(), "2")
        select(range("k").location)
        try ready()
        XCTAssertEqual(state(), "-heading -bold -italic -strikethrough -highlight -code -bulleted-list -numbered-list -checklist -quote +code-block -link -image -table -rule")
        run("bold")
        XCTAssertFalse(doc.undoManager.canUndo, "nothing to do in a block of code")
        select(range("c\n").location)
        tv.addCaret(at: 5)
        settle()
        try ready()
        XCTAssertTrue(state().hasSuffix("-link -image -table"), "two cursors: \(state())")
        select(range("c\n").location)
        run("quote")
        try ready()
        XCTAssertEqual(state(), "0 +quote")
        run("mode-source")
        XCTAssertEqual(toolbar.map(\.id), ["source", "split", "wysiwyg", "diagrams", "diagram"], "the rest only in WYSIWYG")
        run("bold")
        XCTAssertTrue(tv.string.contains("****") || tv.string.contains("**c**"), "commands work in any mode: \(tv.string)")
    }

    // AC-W2, AC-W3, AC-W4, AC-W5: pressed once and again.
    func testExamplesOfTheRequirements() throws {
        for (command, texts) in [
            ("bold", ["‹слово ›", "**‹слово** ›", "‹слово ›"]),
            ("italic", ["сл¦ово", "*сл¦ово*", "сл¦ово"]),
            ("bold", ["¦", "**¦**", "¦"]),
            ("bold", ["‹- a\n\nb›", "‹- **a**\n\n**b›**", "‹- a\n\nb›"]),
            ("heading-2", ["## A¦", "A¦"]),
            ("heading-3", ["## A¦", "### A¦"]),
            ("heading-2", ["A¦\n===", "## A¦"]),
        ] as [(String, [String])] {
            try show(texts[0])
            for want in texts.dropFirst() {
                run(command)
                XCTAssertEqual(marked, want, "\(command) of \(texts[0])")
            }
        }
    }

    // AC-W7: lists of the toolbox are those of znotes (AC-13…AC-22 of the list commands).
    func testListsAreTheCommandsOfTheHost() throws {
        for text in ["а¦", "‹а\n\nб›", "- [x] а¦", "‹- а\n  - б›", "1. а\n2. б¦\n3. в", "‹а\n- б›", "* а¦", "¦"] {
            for (command, list) in [("checklist", ListCommand.toggle(.checklist)), ("bulleted-list", .toggle(.bulleted)), ("numbered-list", .toggle(.numbered))] {
                try show(text)
                run(command)
                let ours = marked
                try show(text)
                tv.performListCommand(list, target: nil)
                settle()
                XCTAssertEqual(ours, marked, "\(command) of \(text)")
            }
        }
    }

    /// The host makes the line breaks of the document from those of the plugin: the same text is still selected.
    func testSelectionInAFileWithOtherLineBreaks() throws {
        try show("‹а›")
        doc.chooseLineEnding(.crlf)
        run("code-block")
        XCTAssertEqual(tv.string, "```\r\nа\r\n```")
        XCTAssertEqual((tv.string as NSString).substring(with: tv.selectedRange()), "а")
    }

    // FR-W17, AC-W8: the window of an image.
    func testImageWindow() throws {
        try show("¦")
        run("image")
        let file = support.appendingPathComponent("img/мой (кот).png")
        run("test-form-file:" + file.path)
        run("test-form-press:0")
        XCTAssertEqual(tv.string, "![](img/мой%20%28кот%29.png)")
        doc.undoManager.undo()
        settle()
        run("image")
        run("test-form-file:" + file.path)
        run("test-form-press:1")
        XCTAssertEqual(tv.string, "", "cancelled")
    }

    // FR-D20, FR-D21, AC-D10: in every mode the list and the commands insert a template after the block with the cursor. One
    // step of Undo brings the text and the selection back.
    func testDiagrams() throws {
        let kinds = ["sequence", "c4-context", "c4-container", "", "class", "state", "er"]
        let commands = ["plantuml", "mermaid"].map { l in kinds.map { "diagram-\(l)-\($0.isEmpty ? (l == "mermaid" ? "flowchart" : "activity") : $0)" } }
            + [["diagram-structurizr-c4-context", "diagram-structurizr-c4-container"]]
        for (mode, before) in [("source", "- a¦\n- b\n\nc"), ("split", "> ‹a›\n\nc"), ("wysiwyg", "| a¦ |\n| - |\n\nc")] {
            try show(before)
            run("mode-" + mode)
            var texts: [String] = []
            for command in commands.joined() {
                run(command)
                texts.append(tv.string)
                let block = marked, language = command.split(separator: "-")[1]
                XCTAssertTrue(block.contains("\n\n```\(language)\n¦"), "\(command): \(block)")
                XCTAssertTrue(block.hasSuffix("\n```\n\nc"), "\(command): \(block)")
                XCTAssertTrue(doc.undoManager.undoMenuItemTitle.contains(L("Схема", "Diagram")))
                doc.undoManager.undo()
                settle()
                XCTAssertEqual(marked, before, "\(command), \(mode)")
                XCTAssertFalse(doc.undoManager.canUndo, "\(command): one step")
            }
            XCTAssertEqual(Set(texts).count, 16)
            // The templates of the language chosen last are the first in the list.
            let (plantuml, mermaid, structurizr) = (texts[0..<7], texts[7..<14], texts[14...])
            for (number, first, order) in [(2, "Structurizr", structurizr + plantuml + mermaid), (1, "Mermaid", mermaid + plantuml + structurizr),
                                      (0, "PlantUML", plantuml + mermaid + structurizr)] {
                run(commands[number][0])
                doc.undoManager.undo()
                settle()
                let options = try item("diagram").options
                XCTAssertEqual(options.map { $0.hasPrefix(first) }, (0..<16).map { $0 < commands[number].count }, "\(options)")
                let bar = PluginToolbarView(frame: NSRect(x: 0, y: 0, width: 1600, height: 30))
                bar.onRun = { [unowned self] item, option in run("\(item.commandID):\(option!)") }
                bar.update(toolbar)
                let list = try XCTUnwrap(bar.button("diagram") as? NSPopUpButton)
                XCTAssertTrue(list.isEnabled)
                // One of another language changes the order, so it is the last.
                for n in [0, commands[number].count - 1, 15] {
                    list.selectItem(at: n)
                    list.sendAction(list.action, to: list.target)
                    XCTAssertEqual(tv.string, Array(order)[n], "\(options[n]), \(mode)")
                    doc.undoManager.undo()
                    settle()
                }
            }
        }
    }

    func testDiagramInAFileWithOtherLineBreaks() throws {
        for before in ["¦", "a¦\r\nb"] {
            try show(before)
            doc.chooseLineEnding(.crlf)
            doc.undoManager.removeAllActions()
            run("diagram-mermaid-er")
            XCTAssertFalse(tv.string.replacingOccurrences(of: "\r\n", with: "").contains { $0.isNewline }, tv.string.debugDescription)
            let at = tv.selectedRange().location
            XCTAssertTrue((tv.string as NSString).substring(to: at).hasSuffix("```mermaid\r\n"))
            XCTAssertTrue((tv.string as NSString).substring(from: at).hasPrefix("erDiagram"))
        }
    }

    // A fence without an end takes all the rest: nothing changes, and the reason is above the text.
    func testNoPlaceForADiagram() throws {
        try show("```\na¦")
        run("diagram:0")
        XCTAssertEqual(marked, "```\na¦")
        XCTAssertFalse(doc.undoManager.canUndo)
        XCTAssertEqual(try item("note").title, L("Блок кода или HTML не закрыт: схема не вставлена", "A block of code or HTML is not closed: no diagram was inserted"))
    }

    // MARK: The bar

    private func bar(_ width: CGFloat) throws -> PluginToolbarView {
        let bar = PluginToolbarView(frame: NSRect(x: 0, y: 0, width: width, height: PluginToolbarView.height))
        bar.update(toolbar)
        bar.layoutSubtreeIfNeeded()
        return bar
    }

    // 30: what does not fit is in the menu of `»`, in any width.
    func testNarrowBar() throws {
        try show("## а¦")
        let all = toolbar.filter { $0.kind != .separator }.map(\.id)
        XCTAssertTrue(try bar(1200).hiddenIDs.isEmpty)
        for width in stride(from: 40, through: 1000, by: 60) as StrideThrough<CGFloat> {
            let bar = try bar(width), hidden = bar.hiddenIDs
            let visible = all.filter { bar.button($0)?.isHidden == false }
            XCTAssertEqual(visible + hidden, all, "\(width)")
            for id in visible { XCTAssertLessThanOrEqual(try XCTUnwrap(bar.button(id)).frame.maxX, width, "\(id), \(width)") }
            XCTAssertEqual(bar.overflowMenu().items.compactMap { $0.identifier?.rawValue }, hidden, "\(width)")
        }
        let bar = try bar(40)
        var chosen: [String] = []
        bar.onRun = { chosen.append($0.commandID + ($1.map { ":\($0)" } ?? "")) }
        let menu = bar.overflowMenu()
        let heading = try XCTUnwrap(menu.items.first { $0.identifier?.rawValue == "heading" }?.submenu)
        XCTAssertEqual(heading.items.map(\.state), [.off, .off, .on, .off, .off, .off, .off])
        heading.performActionForItem(at: 3)
        menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.identifier?.rawValue == "bold" }))
        XCTAssertEqual(chosen, ["heading:3", "bold"])
    }

    /// The lists of actions are as wide as their names. The list of headings has room for every level: the buttons after it
    /// stay in their places.
    func testWidthOfTheLists() throws {
        try show("а¦\n\n| b |\n| - |")
        XCTAssertTrue(try item("diagram").isTitleOnly)
        XCTAssertFalse(try item("heading").isTitleOnly)
        XCTAssertEqual(try item("table").kind, .button)
        let bar = try bar(1200)
        func places() -> [CGFloat] {
            bar.update(toolbar)
            bar.layoutSubtreeIfNeeded()
            return toolbar.filter { $0.kind != .separator }.compactMap { bar.button($0.id)?.frame.minX }
        }
        let before = places()
        XCTAssertGreaterThan(before.count, 10)
        for level in [1, 6, 3, 0] {
            run("heading-\(level)")
            try ready()
            XCTAssertEqual(try item("heading").selectedOption, level)
            XCTAssertEqual(places(), before, "\(level)")
        }
        select(range("b |").location)
        try ready()
        XCTAssertEqual(try item("table").kind, .dropdown)
        XCTAssertTrue(try item("table").isTitleOnly)
    }

    /// The state changes while the user types: the buttons are not made again.
    func testStateDoesNotMakeNewButtons() throws {
        try show("**а** б¦")
        let bar = try bar(1200), bold = try XCTUnwrap(bar.button("bold"))
        XCTAssertEqual(bold.state, .off)
        select(3)
        try ready()
        bar.update(toolbar)
        XCTAssertTrue(bar.button("bold") === bold)
        select(0)
        run("heading-2")
        try ready()
        bar.update(toolbar)
        let list = try XCTUnwrap(bar.button("heading") as? NSPopUpButton)
        XCTAssertEqual((list.cell as? NSPopUpButtonCell)?.menuItem?.title, list.itemTitle(at: 2), "what is drawn")
        bar.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(list.frame.width, list.fittingSize.width, "the whole title is seen")
        select(5)
        try ready()
        bar.update(toolbar)
        XCTAssertEqual(bold.state, .on)
    }
}
