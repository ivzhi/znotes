import XCTest

/// Blocks of Structurizr DSL (IVZH-365): the views of one text, and the list above the picture.
final class MarkdownStructurizrE2ETests: MarkdownTestCase {
    private func block(_ text: String, _ language: String = "structurizr") -> String { "```\(language)\n\(text)\n```\n" }
    private let evil = "<img src=x onerror=alert(1)>\u{202e}"
    private var shop: String {
        """
        workspace {
          model {
            ann = person "Ann"
            shop = softwareSystem "Shop" {
              web = container "Web"
            }
            ann -> web "Buys"
          }
          views {
            systemContext shop around {
              include *
            }
            container shop inside {
              include *
              title "\(evil)"
              default
            }
            custom other {
            }
          }
        }
        """
    }

    private let options = "[...document.querySelectorAll('.diagram select option')].map(o => o.textContent)"
    private let label = "document.querySelector('.diagram .sheet')?.getAttribute('aria-label') ?? 'none'"
    private let chosen = "document.querySelector('.diagram select').value"
    /// As a user does it.
    private func choose(_ number: Int) -> [String: Any] {
        eval("(s => { s.focus(); s.value = \(number); s.dispatchEvent(new Event('change', { bubbles: true })); return 1 })(document.querySelector('.diagram select'))", "x")
    }
    private func post(_ message: String) -> [String: Any] { eval("(webkit.messageHandlers.zn.postMessage('\(message)'), 1)", "x") }

    // AC-1, AC-17, FR-6, FR-24, FR-26, FR-27: the list, its texts, and what stays when the text changes.
    func testTheListOfViews() throws {
        let text = "top\n\n" + block(shop) + "\nend\n"
        let url = try file("a.md", text), before = try Data(contentsOf: url)
        let ann = (text as NSString).range(of: "\"Ann").location + 4
        let around = (text as NSString).range(of: "systemContext shop around {\n      include *\n    }\n")
        XCTAssertNotEqual(around.location, NSNotFound)
        let picture = "document.querySelector('.diagram img')"
        try launch([open(url), command("mode-split"), until(label, "Контейнеры"), eval(options, "options"), eval(chosen, "default"),
                    eval(label, "label"), eval("document.querySelector('.diagram select').getAttribute('aria-label')", "name"),
                    eval("document.querySelectorAll('main img:not(.sheet img)').length", "tags"),
                    choose(0), until(label, "Контекст системы"), eval(chosen, "chosen"),
                    eval("document.activeElement === document.querySelector('.diagram select')", "focus"),
                    // The text changes, and the choice does not.
                    ["op": "select", "range": [ann, 0]], eval("(globalThis.old = \(picture).src, 1)", "x"), ["op": "type", "text": "abel"],
                    until("\(picture).src !== old", "true"), eval(label, "typed"),
                    // An error of the text: the old picture stays, with nothing to choose from.
                    ["op": "type", "text": "\" \" \" \" \""], until("document.querySelector('.diagram .bad')?.innerText ?? ''", "Строка 3"),
                    eval("document.querySelector('.diagram .bad').innerText", "error"), eval(label, "outdated"),
                    eval("document.querySelector('.diagram select').disabled", "disabled"),
                    ["op": "action", "name": "undo:"], until("document.querySelector('.diagram .bad') === null", "true"), eval(label, "undone"),
                    // One that is not drawn stays in the list, without the picture of another one.
                    choose(2), until("document.querySelector('.diagram .bad')?.innerText ?? ''", "custom"),
                    eval("document.querySelector('.diagram .bad').innerText", "custom"), eval("document.querySelectorAll('.diagram img').length", "pictures"),
                    eval("\(options).length", "still"),
                    // Another mode and back.
                    choose(0), until(label, "Контекст системы"), command("mode-source"), pause(300), command("mode-split"),
                    until(label, "Контекст системы"), eval(chosen, "again"),
                    // The view is gone: the default one.
                    ["op": "select", "range": [around.location, around.length]], ["op": "type", "text": " "],
                    until(label, "Контейнеры"), eval(options, "less")])
        let shown = "<img src=x onerror=alert(1)>\\u{202e}"
        let all = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value("options").utf8)) as? [String])
        XCTAssertEqual(all, ["Контекст системы: Shop (around)", "Контейнеры: \(shown) (inside)", "Произвольный вид (other)"])
        XCTAssertEqual(try value("default"), "\"1\"")
        XCTAssertTrue(try value("label").contains("Контейнеры: "))
        XCTAssertEqual(try value("name"), "\"Вид диаграммы\"")
        XCTAssertEqual(try value("tags"), "0", "a title is not HTML")
        XCTAssertEqual(try value("chosen"), "\"0\"")
        XCTAssertEqual(try value("focus"), "true")
        for name in ["typed", "outdated", "undone"] { XCTAssertTrue(try value(name).contains("Контекст системы"), name) }
        XCTAssertTrue(try value("error").contains("person <name>"))
        XCTAssertEqual(try value("disabled"), "true")
        XCTAssertTrue(try value("custom").contains("Вид не поддерживается: custom"))
        XCTAssertEqual(try value("pictures"), "0")
        XCTAssertEqual(try value("still"), "3")
        XCTAssertEqual(try value("again"), "\"0\"")
        XCTAssertFalse(try value("less").contains("around"))
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    // A message of another request, or about a view that is not in the list, changes nothing.
    func testAMessageOfAnotherList() throws {
        let text = block(shop, "Structurizr-DSL"), url = try file("a.md", text)
        let asked = """
            (globalThis.sent = [], (h => { zn.old = zn.drawn; zn.drawn = (n, t, a) => { sent.push([n, t]); return zn.old(n, t, a); }; })(), 1)
            """
        let again = "matchMedia('(prefers-color-scheme: dark)').matches"
        // The system may be dark already, and then the other theme would change nothing.
        try launch([["op": "theme", "index": 1], open(url), command("mode-split"), until(label, "Контейнеры"), eval(asked, "x")]
                   + ["view 1 99 0", "view 1 0 0", "view 9 1 0", "view 1 1 3", "view 1 1 -1", "view 1 1", "view 1 1 0 0", "view x"].map(post)
                   + [["op": "theme", "index": 2], until(again, "true"), until("sent.length", "1"), pause(300), eval(label, "same"), eval("sent", "answers"),
                      post("view 1 2 0"), ["op": "theme", "index": 1], until(again, "false"), until(label, "Контекст системы")])
        XCTAssertTrue(try value("same").contains("Контейнеры"))
        XCTAssertEqual(try value("answers"), "[[1,2]]")
    }

    // FR-20, FR-21, FR-28: what is saved is the view that is seen, a click goes to its declaration, and the page does not jump.
    func testAChosenViewIsLikeAnyDiagram() throws {
        let text = (0..<30).map { "line \($0)\n\n" }.joined() + block(shop) + (0..<60).map { "\nafter \($0)\n" }.joined()
        let url = try file("a.md", text), top = "Math.round(document.querySelector('.diagram').getBoundingClientRect().top)"
        let click = """
            (i => { const r = i.getBoundingClientRect(), [x, y] = [r.left + r.width / 2, r.top + 45 * r.height / i.height];
              i.dispatchEvent(new MouseEvent('click', { clientX: x, clientY: y, bubbles: true })); return 1 })(document.querySelector('.diagram img'))
            """
        try launch([open(url), command("mode-split"), until(label, "none"),
                    eval("(document.querySelector('.diagram').scrollIntoView(), 1)", "x"), until(label, "Контейнеры"), pause(300), eval(top, "before"),
                    choose(0), until(label, "Контекст системы"), pause(300), eval(top, "after"),
                    command("test-save-to", path("saved.svg")), command("diagram-svg"),
                    until("document.getElementById('note').textContent", "сохранена"),
                    eval(click, "x"), pause(500), ["op": "dump", "path": path("clicked")]])
        XCTAssertEqual(try value("before"), try value("after"))
        let svg = try String(contentsOfFile: path("saved.svg"), encoding: .utf8)
        XCTAssertTrue(svg.contains("Ann") && svg.contains("Shop") && !svg.contains(">Web<"), svg)
        let dump = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("clicked"))) as? [String: Any])
        let tabs = (dump["windows"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]]
        let caret = try XCTUnwrap((tabs?.first?["selection"] as? [Int])?.first)
        let line = (text as NSString).substring(with: (text as NSString).lineRange(for: NSRange(location: caret, length: 0)))
        XCTAssertTrue(line.contains("person \"Ann\""), line)
    }

    // AC-1: the formatted text shows the default view, and the large window too, whatever is chosen on the page.
    func testTheDefaultViewInTheText() throws {
        let url = try file("a.md", "top\n\n" + block(shop) + "\nend\n"), before = try Data(contentsOf: url)
        try launch([open(url), command("mode-split"), until(label, "Контейнеры"), choose(0), until(label, "Контекст системы"), command("diagram-open"),
                    ["op": "pluginUntil", "name": "\(id)/test-large", "path": path("large.json"), "pattern": "\"open\":true", "timeout": 20],
                    command("test-large-key", "escape"), command("mode-wysiwyg"), state("\"drawn\":1,", timeout: 40), md("text")])
        XCTAssertTrue(try XCTUnwrap(json("large.json")["title"] as? String).contains("Контейнеры"))
        let diagrams = try XCTUnwrap(json("text.md")["diagrams"] as? [[String: Any]])
        XCTAssertTrue(try XCTUnwrap(diagrams.first?["label"] as? String).contains("Контейнеры"))
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    // FR-6: a view that takes too long is stopped alone. The list stays, whether the view was chosen or is the first one.
    func testASlowViewLeavesTheList() throws {
        let dsl = try String(contentsOf: packageRoot.appendingPathComponent("plugins/markdown/tests/structurizr/slow-first-view.dsl"), encoding: .utf8)
        let stopped = "document.querySelector('.diagram .bad')?.innerText ?? ''"
        let state = "[document.querySelectorAll('.diagram option').length, \(chosen), document.querySelector('.diagram select').disabled, document.querySelectorAll('.diagram img').length]"
        try launch([["op": "theme", "index": 1], open(try file("a.md", block(dsl))), command("mode-split"), until(stopped, "дольше 10 секунд", timeout: 30), eval(state, "first"),
                    choose(1), until(label, "Контекст системы"), eval(state, "small"),
                    // Its answer is remembered, so the other theme makes it slow again.
                    ["op": "theme", "index": 2], until("matchMedia('(prefers-color-scheme: dark)').matches", "true"), pause(500),
                    choose(0), until(stopped, "дольше 10 секунд", timeout: 30), eval(state, "chosen"),
                    choose(1), until("(\(label)) + document.querySelectorAll('.diagram .bad').length", "Контекст системы: System 00")])
        XCTAssertEqual(try value("first"), "[2,\"0\",false,0]")
        XCTAssertEqual(try value("small"), "[2,\"1\",false,1]")
        XCTAssertEqual(try value("chosen"), "[2,\"0\",false,0]")
    }

    // AC-7, FR-6, FR-16: views that nobody has described, one view without a list, warnings under a picture.
    func testOtherTexts() throws {
        let made = "workspace {\n  model {\n    softwareSystem A {\n      container B\n    }\n  }\n}"
        let one = "workspace {\n  model {\n    !script groovy {\n    }\n    person A\n  }\n  views {\n    systemLandscape {\n      include *\n    }\n  }\n}"
        let text = [block(made), block(one), block("a -> b"), block("workspace {\n  model {\n  }\n}")].joined(separator: "\n")
        let all = "[...document.querySelectorAll('.diagram')]"
        try launch([open(try file("a.md", text)), command("mode-split"),
                    until("\(all).map(d => d.querySelector('img') ? 'image' : d.querySelector('.bad') ? 'error' : '')", "[\"image\",\"image\",\"error\",\"error\"]"),
                    eval("\(all).map(d => [...d.querySelectorAll('option')].map(o => o.textContent))", "lists"),
                    eval("\(all).map(d => d.querySelector('figcaption, .bad')?.innerText ?? '')", "texts")])
        let lists = try value("lists")
        XCTAssertEqual(lists, #"[["Ландшафт систем — создан автоматически","Контекст системы: A — создан автоматически","Контейнеры: A — создан автоматически"],[],[],[]]"#)
        let texts = try value("texts")
        for part in ["Модель может быть неполной: команды в строках 3 не выполнены", "Строка 1 диаграммы: Текст должен начинаться с workspace", "Нечего показывать"] {
            XCTAssertTrue(texts.contains(part), texts)
        }
    }

    // AC-6, AC-8, AC-14, FR-6, FR-7: steps, instances in nodes, a filtered view without the one it is taken from, and a click on an instance.
    func testStepsAndDeployment() throws {
        let dsl = """
            workspace {
              model {
                a = softwareSystem "Shop" "" "Ours"
                b = softwareSystem "Bank"
                a -> b "Pays"
                deploymentEnvironment "Live" {
                  deploymentNode "Server" "" "Linux" "" 4 {
                    instanceOf a {
                      healthCheck "Up" "https://example.com"
                    }
                  }
                }
              }
              views {
                deployment * "Live" live {
                  include *
                }
                dynamic * steps {
                  a -> b
                  b -> a "Answers"
                }
                systemLandscape all {
                  include *
                }
                filtered all include "Ours" ours
              }
            }
            """
        let text = "top\n\n" + block(dsl)
        let click = """
            (i => { const r = i.getBoundingClientRect(), [x, y] = [r.left + r.width / 2, r.top + 70 * r.height / i.height];
              i.dispatchEvent(new MouseEvent('click', { clientX: x, clientY: y, bubbles: true })); return 1 })(document.querySelector('.diagram img'))
            """
        func save(_ name: String) -> [[String: Any]] {
            [command("test-save-to", path(name)), command("diagram-svg"), until("document.getElementById('note').textContent", "сохранена"),
             eval("(document.getElementById('note').textContent = '', 1)", "x")]
        }
        // In parts: one expression of this length takes the compiler too long.
        var ops: [[String: Any]] = [open(try file("a.md", text)), command("mode-split"), until(label, "Live"), eval(options, "options")]
        ops.append(eval("document.querySelectorAll('.diagram figcaption, .diagram .bad').length", "remarks"))
        ops += save("live.svg")
        ops += [choose(1), until(label, "Динамика")]
        ops += save("steps.svg")
        ops += [choose(2), until(label, "По тегам")]
        ops += save("ours.svg")
        ops += [choose(0), until(label, "Live"), eval(click, "x"), pause(500)]
        ops.append(["op": "dump", "path": path("clicked")])
        try launch(ops)
        let all = try value("options")
        XCTAssertTrue(all.contains("(live)") && all.contains("(steps)") && all.contains("(ours)") && !all.contains("(all)"), all)
        XCTAssertEqual(try value("remarks"), "0")
        func svg(_ name: String) throws -> String { try String(contentsOfFile: path(name), encoding: .utf8) }
        let (live, steps, ours) = (try svg("live.svg"), try svg("steps.svg"), try svg("ours.svg"))
        for part in [">Server x4<", ">[Deployment Node: Linux]<", ">Shop<"] { XCTAssertTrue(live.contains(part), part) }
        for part in [">1: Pays<", ">2: Answers<"] { XCTAssertTrue(steps.contains(part), part) }
        XCTAssertTrue(ours.contains(">Shop<") && !ours.contains(">Bank<"), ours)
        let dump = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("clicked"))) as? [String: Any])
        let tabs = (dump["windows"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]]
        let caret = try XCTUnwrap((tabs?.first?["selection"] as? [Int])?.first)
        let line = (text as NSString).substring(with: (text as NSString).lineRange(for: NSRange(location: caret, length: 0)))
        XCTAssertTrue(line.contains("instanceOf a"), line)
    }
}
