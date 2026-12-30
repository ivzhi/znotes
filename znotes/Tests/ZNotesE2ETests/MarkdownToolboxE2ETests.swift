import AppKit
import XCTest

/// End-to-end tests of the toolbox of the Markdown plugin: languages, focus, a narrow window, shortcuts, and the windows of
/// links and images. Numbers in comments are the criteria of the plan.
final class MarkdownToolboxE2ETests: MarkdownTestCase {
    private let ready = "\"toolbox\":true"
    private func select(_ location: Int, _ length: Int = 0) -> [String: Any] { ["op": "select", "range": [location, length]] }
    private func click(_ id: String, option: Int? = nil) -> [String: Any] {
        ["op": "toolbarClick", "name": id].merging(option.map { ["index": $0] } ?? [:]) { $1 }
    }
    private func key(_ shortcut: String) -> [String: Any] { ["op": "system-key", "name": shortcut] }
    /// The window of a link or an image → `<name>.form`.
    private func form(_ name: String) -> [String: Any] { command("test-form-state", path(name + ".form")) }
    /// Presses a button. Then the window is closed, or another one has the button `next`.
    private func answer(_ button: Int, next: String? = nil) -> [[String: Any]] {
        [command("test-form-press", "\(button)"), formUntil(next ?? "\"open\":false"), pause(100)]
    }
    private var opened: [String: Any] { formUntil("\"open\":true") }
    private func text(_ name: String) throws -> String { try XCTUnwrap(json(name + ".ui")["text"] as? String) }
    private func focus(_ name: String) throws -> String { try XCTUnwrap(json(name + ".ui")["focus"] as? String) }
    private func item(_ id: String, _ name: String) throws -> [String: Any] {
        try XCTUnwrap((json(name + ".ui")["toolbar"] as? [[String: Any]])?.first { $0["id"] as? String == id }, id)
    }

    private let buttons = ["heading", "bold", "italic", "strikethrough", "highlight", "code", "bulleted-list", "numbered-list", "checklist",
                           "quote", "code-block", "link", "image", "table", "rule", "diagram"]

    // 2, 28, FR-W11: names of the buttons, commands and windows in both languages.
    func testTextsInTwoLanguages() throws {
        let names = [
            "ru": ["Заголовок", "Жирный", "Курсив", "Зачёркнутый", "Выделение цветом", "Код", "Маркированный список", "Нумерованный список", "Чеклист",
                   "Цитата", "Блок кода", "Ссылка…", "Картинка…", "Таблица…", "Линия", "Схема"],
            "en": ["Heading", "Bold", "Italic", "Strikethrough", "Highlight", "Code", "Bulleted List", "Numbered List", "Checklist",
                   "Quote", "Code Block", "Link…", "Image…", "Table…", "Horizontal Line", "Diagram"],
        ]
        let windows = [
            "ru": ("Ссылка", ["Вставить", "Отмена"], "Картинка", "Документ ещё не сохранён", ["Сохранить документ", "Вставить полный путь", "Отмена"]),
            "en": ("Link", ["Insert", "Cancel"], "Image", "The document is not saved yet", ["Save Document", "Insert Full Path", "Cancel"]),
        ]
        for (language, names) in names {
            var steps: [[String: Any]] = [["op": "new"], ["op": "attachPlugin", "name": id], command("mode-wysiwyg"), state(ready), ui("bar"),
                                          command("link"), command("test-form", "a\nb"), form("link")]
            steps += answer(1)
            steps += [command("image"), command("test-form-file", path("a.png")), form("image")]
            steps += answer(0, next: language == "ru" ? "Вставить полный путь" : "Insert Full Path")
            steps.append(form("question"))
            steps += answer(2)
            steps.append(ui("end"))
            try launch(steps, env: ["ZNOTES_LANG": language])
            let items = try XCTUnwrap(json("bar.ui")["toolbar"] as? [[String: Any]]).filter { buttons.contains($0["id"] as? String ?? "") }
            XCTAssertEqual(items.compactMap { $0["id"] as? String }, buttons)
            XCTAssertEqual(items.compactMap { $0["title"] as? String }, names)
            XCTAssertEqual(items.compactMap { $0["label"] as? String }, names)
            XCTAssertEqual(items[1]["tip"] as? String, names[1] + " (⌘B)")
            XCTAssertEqual(items[0]["tip"] as? String, names[0] + " (⌥⌘0…⌥⌘6)")
            let menu = titles(try XCTUnwrap(json("bar.ui")["menu"] as? [[String: Any]]))
            for name in names.dropFirst().dropLast() + ["PlantUML", "Mermaid"].map({ "\($0): \(language == "ru" ? "классы" : "Classes")" }) { XCTAssertTrue(menu.contains(name), name) }
            for name in language == "ru" ? ["контекст C4", "контейнеры C4"] : ["C4 Context", "C4 Containers"] { XCTAssertTrue(menu.contains("Structurizr: " + name), name) }
            for name in [language == "ru" ? "Обычный текст" : "Plain Text"] + (1...6).map({ "\(names[0]) \($0)" }) { XCTAssertTrue(menu.contains(name), name) }
            let want = try XCTUnwrap(windows[language])
            XCTAssertEqual(try json("link.form")["title"] as? String, want.0)
            XCTAssertEqual(try json("link.form")["buttons"] as? [String], want.1)
            XCTAssertEqual(try json("image.form")["title"] as? String, want.2)
            XCTAssertEqual(try json("question.form")["title"] as? String, want.3)
            XCTAssertEqual(try json("question.form")["buttons"] as? [String], want.4)
            XCTAssertEqual(try text("end"), "", "every window was cancelled")
            for f in ["bar", "end"] { try FileManager.default.removeItem(atPath: path(f + ".ui")) }
        }
    }

    // 30, FR-W12: the focus stays in the text; in a narrow window every button is in the menu of `»`.
    func testFocusAndNarrowWindow() throws {
        try launch([open(try file("a.md", "one two")), command("mode-wysiwyg"), state(ready), select(0, 3),
                    click("bold"), state(ready), ui("bold"), click("heading", option: 2), state(ready), ui("heading"),
                    ["op": "window-width", "size": 420], pause(200), ui("narrow"),
                    ["op": "toolbarMore", "name": "italic"], state(ready), ui("italic"),
                    ["op": "toolbarMore", "name": "heading", "index": 0], state(ready), ui("plain"),
                    ["op": "window-width", "size": 1200], pause(200), ui("wide")])
        for name in ["bold", "heading", "italic", "plain"] { XCTAssertTrue(try focus(name).contains("TextView"), name) }
        XCTAssertEqual(try text("bold"), "**one** two")
        XCTAssertEqual(try json("bold.ui")["selection"] as? [Int], [2, 3])
        XCTAssertEqual(try pressed("bold"), ["wysiwyg", "bold"])
        XCTAssertEqual(try item("heading", "heading")["selected"] as? Int, 2)
        XCTAssertEqual(try text("heading"), "## **one** two")
        let hidden = try XCTUnwrap(json("narrow.ui")["toolbarMore"] as? [String])
        XCTAssertTrue(hidden.contains("italic") && hidden.contains("rule"), "\(hidden)")
        XCTAssertEqual(hidden, buttons.suffix(hidden.count), "in their order")
        XCTAssertEqual(try text("italic"), "## ***one*** two")
        XCTAssertEqual(try text("plain"), hidden.contains("heading") ? "***one*** two" : "## ***one*** two")
        XCTAssertEqual(try json("wide.ui")["toolbarMore"] as? [String], [])
    }

    /// In a window of the usual width every button is on the bar, in every language of znotes. In a table the button "Table"
    /// is a list with its name, and only "Diagram" may be in the menu of `»`.
    func testUsualWidthInEveryLanguage() throws {
        let folder = root.appendingPathComponent("plugins")
        try FileManager.default.copyItem(at: dist(), to: folder)
        for name in ["lang-es", "lang-pt-br", "lang-pt-pt"] {
            try FileManager.default.copyItem(at: packageRoot.appendingPathComponent("plugins/\(name)"), to: folder.appendingPathComponent(name))
        }
        let a = try file("a.md", "one\n\n| b |\n| - |\n| c |\n")
        for (language, title) in [("ru", "Схема"), ("en", "Diagram"), ("es", "Diagrama"), ("pt-BR", "Diagrama"), ("pt-PT", "Diagrama")] {
            try launch([["op": "window-width", "size": 900], open(a), command("mode-wysiwyg"), state(ready), select(0), state(ready), pause(200),
                        ui("text"),
                        select(7), state(ready), pause(200), ui("table")],
                       env: ["ZNOTES_LANG": language, "ZNOTES_BUILTIN_PLUGINS_DIR": folder.path])
            XCTAssertEqual(try item("diagram", "text")["title"] as? String, title, language)
            XCTAssertEqual(try json("text.ui")["toolbarMore"] as? [String], [], language)
            let hidden = try XCTUnwrap(json("table.ui")["toolbarMore"] as? [String])
            XCTAssertTrue(hidden.isEmpty || hidden == ["diagram"], "\(language): \(hidden)")
            for name in ["text", "table"] { try FileManager.default.removeItem(atPath: path(name + ".ui")) }
        }
    }

    // 3, 33, FR-W18: shortcuts work in the text and nowhere else; a click in the menu works always.
    func testShortcutsNeedTheFocusInTheText() throws {
        let keys = ["cmd+b", "cmd+k", "opt+cmd+1"]
        let a = try file("a.md", "one"), plain = try file("b.txt", "two")
        var steps: [[String: Any]] = [open(a), command("mode-wysiwyg"), state(ready), select(0, 3)]
        steps += [["op": "console-toggle"], uiUntil("focus", hasNot: "ZTextView"), ui("terminal")]
        steps += keys.map(key) + [form("terminal"), ui("terminal-after")]
        steps += [["op": "console-toggle"], pause(300), ["op": "find", "path": "one"], pause(200), ui("find")]
        steps += keys.map(key) + [form("find"), ui("find-after"), command("bold"), state(ready), ui("menu")]
        steps += [["op": "command", "name": "cancelOperation:"], pause(100), open(plain), pause(200)]
        steps += keys.map(key) + [ui("plain")]
        try launch(steps)
        for name in ["terminal", "find"] {
            XCTAssertFalse(try focus(name).contains("ZTextView"), name)
            XCTAssertEqual(try text(name + "-after"), "one", name)
            XCTAssertEqual(try json(name + ".form")["open"] as? Bool, false, name)
        }
        XCTAssertEqual(try text("menu"), "**one**")
        XCTAssertEqual(try text("plain"), "two")

        // In the text all of them work.
        let c = try file("c.md", "one")
        steps = [open(c), command("mode-source"), command("mode-wysiwyg"), state(ready), select(0, 3), key("cmd+b"), key("cmd+i"), key("opt+cmd+1"), ui("keys")]
        for level in 2...6 { steps += [key("opt+cmd+\(level)"), ui("h\(level)")] }
        steps += [key("opt+cmd+0"), ui("h0"), key("cmd+k"), opened, ui("k"), form("k")] + answer(1)
        try launch(steps)
        XCTAssertEqual(try text("keys"), "# ***one***")
        for level in 2...6 { XCTAssertEqual(try text("h\(level)"), String(repeating: "#", count: level) + " ***one***") }
        XCTAssertEqual(try text("h0"), "***one***")
        XCTAssertEqual(try json("k.form")["open"] as? Bool, true)
    }

    // A markup with too much work: in every mode a command says so and changes nothing, and no window opens.
    func testMarkupThatIsTooHard() throws {
        let long = String(repeating: "a", count: 50_000) + " " + String(repeating: "*a* ", count: 25_000)
        let message = "Слишком сложная разметка: команда не выполнена"
        let undo: [String: Any] = ["op": "action", "name": "undo:"]
        var steps: [[String: Any]] = [open(try file("a.md", long + "\n\nend\n")), command("mode-wysiwyg"), state(ready), select(0),
                                      state(ready), click("bold"), ui("wysiwyg-bold"), click("link"), pause(300), ui("wysiwyg-link"),
                                      form("wysiwyg"), undo, ui("wysiwyg-undo")]
        steps += [command("mode-source"), select(0), command("bold"), ui("source-bold"), command("link"), pause(300), ui("source-link"),
                  form("source"), undo, ui("source-undo")]
        steps += [command("mode-split"), state("\"fresh\":true", timeout: 30), select(0), command("bold"),
                  until("document.querySelector('#note')?.textContent", message), ui("split-bold"), command("link"), pause(300),
                  form("split"), undo, ui("split-undo")]
        // Next to it everything works.
        steps += [command("mode-wysiwyg"), state(ready), select(long.count + 2, 3), state(ready), click("bold"), state(ready), ui("end")]
        try launch(steps)
        for name in ["wysiwyg-bold", "wysiwyg-link", "wysiwyg-undo", "source-bold", "source-link", "source-undo", "split-bold", "split-undo"] {
            XCTAssertTrue(try text(name) == long + "\n\nend\n", name)
            XCTAssertEqual(try json(name + ".ui")["selection"] as? [Int], [0, 0], name)
        }
        for name in ["wysiwyg-bold", "wysiwyg-link", "source-bold", "source-link"] {
            XCTAssertEqual(try item("note", name)["title"] as? String, message, name)
        }
        for name in ["wysiwyg", "source", "split"] { XCTAssertEqual(try json(name + ".form")["open"] as? Bool, false, name) }
        XCTAssertTrue(try text("end") == long + "\n\n**end**\n")
    }

    // FR-W14: a new link, its change, "Remove link", "Cancel". The address must not be empty.
    func testLinkWindow() throws {
        var steps: [[String: Any]] = [open(try file("a.md", "one two")), command("mode-wysiwyg"), state(ready), select(0, 3),
                                      click("link"), opened, form("new")]
        steps += [command("test-form", "one\nhttp://a.example")] + answer(0) + [state(ready), ui("new"), click("link"), opened, form("edit")]
        steps += [command("test-form", "One\nb (c).md")] + answer(0) + [state(ready), ui("edit"), command("link"), opened]
        steps += [command("test-form", "x\ny")] + answer(1) + [ui("cancel"), command("link"), opened] + answer(2)
        steps += [state(ready), ui("removed"), ["op": "action", "name": "undo:"], state(ready), ui("undone")]
        try launch(steps)
        let new = try json("new.form")
        XCTAssertEqual(new["text"] as? String, "one")
        XCTAssertEqual(new["url"] as? String, "")
        XCTAssertEqual(new["sheet"] as? Bool, true)
        XCTAssertEqual(new["buttons"] as? [String], ["-Вставить", "Отмена"], "nothing to insert without an address")
        XCTAssertEqual(try text("new"), "[one](http://a.example) two")
        XCTAssertTrue(try pressed("new").contains("link"))
        XCTAssertTrue(try focus("new").contains("TextView"))
        XCTAssertEqual(try json("edit.form")["url"] as? String, "http://a.example")
        XCTAssertEqual(try json("edit.form")["buttons"] as? [String], ["Готово", "Отмена", "Убрать ссылку"])
        XCTAssertEqual(try text("edit"), "[One](b%20(c).md) two")
        XCTAssertEqual(try text("cancel"), "[One](b%20(c).md) two")
        XCTAssertEqual(try text("removed"), "One two")
        XCTAssertEqual(try text("undone"), "[One](b%20(c).md) two")
    }

    // AC-W8, FR-W17: the path from the folder of the file; the image is seen in both modes.
    func testImageOfASavedFile() throws {
        _ = try png("img/мой кот.png", 40, 30)
        var steps: [[String: Any]] = [open(try file("a.md", "x\n\n")), command("mode-wysiwyg"), state(ready), select(3), command("image"), opened]
        steps += [command("test-form-file", path("img/мой кот.png")), form("chosen")] + answer(0)
        steps += [ui("inserted"), select(0), state("image (40"), md("wysiwyg"), command("mode-split"),
                  until("[...document.images].map((i) => i.naturalWidth).join()", "40")]
        try launch(steps)
        XCTAssertEqual(try json("chosen.form")["url"] as? String, "img/мой%20кот.png")
        XCTAssertEqual(try text("inserted"), "x\n\n![](img/мой%20кот.png)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path("мой кот.png")), "the image is not copied")
    }

    // 32, FR-W17: an image in a document without a file.
    func testImageOfAnUntitledDocument() throws {
        _ = try png("img/кот 1.png", 40, 30)
        func start(_ name: String) -> [[String: Any]] {
            [["op": "new"], ["op": "attachPlugin", "name": id], command("mode-wysiwyg"), state(ready), ["op": "type", "text": "x"], command("image"), opened,
             command("test-form-file", path("img/кот 1.png"))] + answer(0, next: "Вставить полный путь") + [form(name)]
        }
        func place(_ name: String?) -> [String: Any] { ["op": "save-place"].merging(name.map { ["path": path($0)] } ?? [:]) { $1 } }
        // The full path.
        var steps = start("full") + answer(1) + [ui("full")]
        // Saved.
        steps += [place("saved.md")] + start("save") + answer(0) + [["op": "text-wait", "text": "![]("], ui("save")]
        // "Cancel" in the question, and in the panel where to save. Then ⌘S.
        steps += start("no") + answer(2) + [ui("no")]
        steps += [place(nil)] + start("panel") + answer(0) + [pause(500), ui("panel"), place("later.md"), ["op": "save"], uiUntil("dirty", has: "false"), ui("later")]
        try launch(steps)
        for name in ["full", "save", "no", "panel"] {
            XCTAssertEqual(try json(name + ".form")["buttons"] as? [String], ["Сохранить документ", "Вставить полный путь", "Отмена"], name)
        }
        XCTAssertTrue(try text("full").hasPrefix("x![](/") && text("full").hasSuffix("/img/кот%201.png)"))
        XCTAssertEqual(try text("save"), "x![](img/кот%201.png)")
        XCTAssertEqual(try String(contentsOfFile: path("saved.md"), encoding: .utf8), "x")
        for name in ["no", "panel", "later"] { XCTAssertEqual(try text(name), "x", name) }
        XCTAssertEqual(try String(contentsOfFile: path("later.md"), encoding: .utf8), "x")
    }
}
