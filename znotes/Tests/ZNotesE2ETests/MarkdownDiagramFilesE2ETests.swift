import AppKit
import XCTest

/// Files of diagrams and images that are diagrams (IVZH-263).
final class MarkdownDiagramFilesE2ETests: MarkdownTestCase {
    private let pictures = "document.querySelectorAll('.pic .diagram img').length"
    private let errors = "document.querySelectorAll('.pic .diagram .bad').length"
    private let width = "document.querySelector('.pic .diagram img').getAttribute('width')"
    private let words = "document.querySelector('main').innerText"
    private let fromServers = "[...document.images].filter(i => /plantuml\\.com|127\\.0\\.0\\.1/.test(i.src)).length"
    /// "@startuml\nAlice -> Bob: Привет\n@enduml\n", as the code of the documentation of PlantUML makes it.
    private let encoded = "https://www.plantuml.com/plantuml/png/SoWkIImgAStDuNBCoKnELT2rKt3AJx9Ik33_OiE57HSsNTXwiOdB8JKl1QG40000"

    private func images(_ name: String) throws -> [String: String] { try XCTUnwrap(json(name + ".md")["images"] as? [String: String]) }
    private func requests(_ name: String) throws -> [String] { try XCTUnwrap(json(name + ".md")["requests"] as? [String]) }

    /// Raw DEFLATE in the 64 signs of PlantUML.
    private func pack(_ data: Data) throws -> String {
        let signs = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-_")
        let bytes = [UInt8](try (data as NSData).compressed(using: .zlib) as Data)
        var out = ""
        for i in stride(from: 0, to: bytes.count, by: 3) {
            let n = (0..<3).reduce(0) { $0 << 8 | (i + $1 < bytes.count ? Int(bytes[i + $1]) : 0) }
            for shift in [18, 12, 6, 0] { out.append(signs[n >> shift & 63]) }
        }
        return out
    }

    // FR-D7, FR-D25: a file of every extension is its text and its diagram, and no rule of Markdown touches it.
    func testFilesOfEveryExtension() throws {
        let uml = "@startuml\r\nA -> B : # **not** markdown\r\n@enduml\r\n", mermaid = "graph TD\n  A-->B\n"
        let files = [("a.puml", uml), ("b.plantuml", uml.replacingOccurrences(of: "\r", with: "")), ("c.pu", "A -> B : **x**\n"),
                     ("d.mmd", mermaid), ("e.mermaid", mermaid)]
        for (name, text) in files {
            let url = try file(name, text)
            let comment = name.hasSuffix("mmd") || name.hasSuffix("mermaid") ? "%% note\n" : "' note\n"
            try launch([open(url), state("\"mode\":\"split\""), until("document.querySelectorAll('.diagram img').length", "1", timeout: 40),
                        eval("[document.querySelectorAll('h1, strong').length, document.querySelectorAll('.diagram').length].join()", "made"),
                        command("mode-wysiwyg"), pause(500), md("asked"),
                        ["op": "save"], pause(300), ["op": "write-file", "path": path("untouched"), "text": ""],
                        ["op": "select", "range": [0, 0]], ["op": "type", "text": comment], pause(300), ["op": "save"], pause(500)])
            XCTAssertEqual(try value("made"), "\"0,1\"", name)
            XCTAssertEqual(try json("asked.md")["mode"] as? String, "split", name)
            let lines = text.contains("\r\n") ? comment.replacingOccurrences(of: "\n", with: "\r\n") : comment
            XCTAssertEqual(try Data(contentsOf: url), Data((lines + text).utf8), name)
        }
    }

    // FR-D8, FR-D9, FR-D23: images of files and of plantuml.com in the preview; nothing is asked from a server.
    func testImagesInThePreview() throws {
        let server = try CountingServer(answer: try png("", 4, 4))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc/sub"), withIntermediateDirectories: true)
        _ = try file("doc/x.puml", "A -> B")
        _ = try file("doc/sub/y.mmd", "graph TD; A-->B")
        _ = try file("outside.puml", "class Outside")
        let include = "!include http://127.0.0.1:\(server.port)/a.puml\nA -> B".utf8.map { String(format: "%02x", $0) }.joined()
        let bomb = try pack(Data(repeating: 65, count: 8 << 20))
        let text = ["x.puml", "sub/y.mmd", encoded, "https://plantuml.com/plantuml/png/~h\(include)",
                    "https://www.plantuml.com/plantuml/png/!!!!", "https://plantuml.com/plantuml/svg/\(bomb)", "../outside.puml",
                    "https://mermaid.ink/img/abc"].map { "![a](\($0))\n" }.joined(separator: "\n")
        let url = try file("doc/a.md", text)
        try launch([open(url), command("mode-split"), until(pictures, "3", timeout: 40), until(errors, "4", timeout: 40),
                    eval(words, "words"), md("before"),
                    eval("document.querySelector('.pic .diagram .bad button[type=button]') && 1", "x")])
        let shown = try value("words")
        XCTAssertTrue(shown.contains("Адрес plantuml.com повреждён"), shown)
        XCTAssertTrue(shown.contains("Адрес картинки содержит текст схемы. Нарисовано здесь"), shown)
        XCTAssertTrue(shown.contains("Загрузка отправит текст схемы на mermaid.ink"), shown)
        XCTAssertEqual(try requests("before"), [])
        XCTAssertEqual(server.stop(), 0)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    // AC-D7, FR-D9: a file outside the folder after "Allow"; "Load" of images never asks plantuml.com.
    func testAllowRefreshAndLoad() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc"), withIntermediateDirectories: true)
        _ = try file("doc/x.puml", "A -> B")
        _ = try file("outside.puml", "class Outside")
        let text = "![a](x.puml)\n\n![b](../outside.puml)\n\n![c](\(encoded))\n"
        let url = try file("doc/a.md", text)
        try launch([open(url), command("mode-split"), until(pictures, "2", timeout: 40), until(errors, "1"), eval(width, "narrow"),
                    eval("document.querySelector('.pic .diagram .bad button').click(), 1", "x"), until(pictures, "3", timeout: 40),
                    ["op": "write-file", "path": path("doc/x.puml"), "text": "Alice -> Bob : a much longer message than before"],
                    command("refresh"), pause(3000), eval(width, "wide"),
                    command("load-images"), pause(1000), eval(pictures, "after"), eval(fromServers, "asked"), md("loaded")])
        XCTAssertNotEqual(try value("narrow"), try value("wide"))
        XCTAssertEqual(try value("after"), "3")
        XCTAssertEqual(try value("asked"), "0")
        XCTAssertEqual(try requests("loaded"), [])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    // The size that the author of an <img> says, and the words for a file of a picture outside the folder.
    func testSizeOfAnImageAndAFileOutside() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc"), withIntermediateDirectories: true)
        _ = try file("doc/x.puml", "Alice -> Bob : a message that is long enough")
        _ = try file("outside.puml", "class Outside")
        let url = try file("doc/a.md", "<img src=\"x.puml\" width=\"50\">\n\n![b](../outside.puml)\n")
        let shownWidth = "Math.round(document.querySelector('.pic .diagram img').getBoundingClientRect().width)"
        try launch([open(url), command("mode-split"), until(pictures, "1", timeout: 40), until(errors, "1"),
                    eval(shownWidth, "small"), eval(words, "words")])
        XCTAssertEqual(try value("small"), "50")
        XCTAssertTrue(try value("words").contains("Файл схемы лежит не в папке документа"))
        XCTAssertFalse(try value("words").contains("подключает"))
    }

    // IVZH-320: with only a height the place is as wide as the picture, as for an ordinary image; a width works as before.
    func testHeightOfAnImage() throws {
        _ = try file("x.puml", "Alice -> Bob : a message that is long enough")
        let sizes = ["height=\"30\"", "height=\"9000\"", "width=\"50\"", "width=\"50\" height=\"30\"", "width=\"50%\" height=\"30\""]
        let url = try file("a.md", sizes.map { "<img src=\"x.puml\" \($0)>\n" }.joined(separator: "\n"))
        // Of every picture: its own size, the shown size, the width of the sheet around it.
        let shown = """
            [...document.querySelectorAll('.pic .diagram img')].map(i => { const r = i.getBoundingClientRect();
              return [i.getAttribute('width'), i.getAttribute('height'), r.width, r.height,
                i.parentElement.getBoundingClientRect().width].join(' '); }).join()
            """
        let press = { (act: String) in "document.querySelector('.pic .diagram button[data-act=\(act)]').click(), 1" }
        try launch([open(url), command("mode-split"), until(pictures, "5", timeout: 40), eval(shown, "first"),
                    eval(press("in"), "x"), pause(300), eval(shown, "larger"),
                    eval(press("fit"), "x"), pause(300), eval(shown, "fitted")])
        let numbers = { (name: String) in
            try self.value(name).trimmingCharacters(in: ["\""]).split(separator: ",").map { $0.split(separator: " ").compactMap { Double($0) } }
        }
        let all = try numbers("first")
        XCTAssertEqual(all.map(\.count), [5, 5, 5, 5, 5])
        let (width, height) = (all[0][0], all[0][1])
        XCTAssertGreaterThan(height, 30)
        XCTAssertEqual(all[0][3], 30, accuracy: 0.5)
        XCTAssertEqual(all[0][2], 30 * width / height, accuracy: 0.5)
        XCTAssertEqual(all[0][4], all[0][2], accuracy: 0.5)
        XCTAssertEqual(all[1][2], width, accuracy: 0.5, "not larger than itself")
        XCTAssertEqual(all[2][2], 50, accuracy: 0.5)
        XCTAssertEqual(all[2][3], 50 * height / width, accuracy: 0.5)
        XCTAssertEqual(all[3][2], 50, accuracy: 0.5)
        XCTAssertEqual(all[4][2], min(width, all[4][4]), accuracy: 0.5)
        XCTAssertGreaterThan(try numbers("larger")[0][2], all[0][2] + 1)
        XCTAssertEqual(try numbers("fitted"), all)
    }

    // A file too long for the preview opens as its source, whatever was chosen before.
    func testABigFile() throws {
        let big = try file("big.puml", String(repeating: "' a comment\n", count: 200_000))
        try launch([open(try file("a.md", "a")), command("mode-split"), command("mode-source"), open(big), pause(2000), md("big")])
        XCTAssertEqual(try json("big.md")["big"] as? Bool, true)
        XCTAssertEqual(try json("big.md")["mode"] as? String, "source")
    }

    // With IVZH-265: a file shows all its diagrams, as a block and a picture of the same text do.
    func testSeveralDiagramsInAFile() throws {
        let uml = "@startuml\nA -> B\n@enduml\n@startuml\n!include y.iuml\n@enduml\n"
        _ = try file("y.iuml", "class Included")
        let puml = try file("x.puml", uml)
        let doc = "![a](x.puml)\n\n```uml\n\(uml)```\n"
        let a = try file("a.md", doc)
        let mmd = "::: mermaid\ngraph TD; A-->B\n:::\n"
        let size = "[...document.querySelectorAll('.diagram img')].map(i => i.getAttribute('width') + 'x' + i.getAttribute('height')).join()"
        let drawn = "document.querySelectorAll('.diagram img').length"
        let svg = "document.querySelectorAll('.diagram button[data-act=svg]').length"
        let end = (uml as NSString).range(of: "@enduml", options: .backwards).location
        try launch([open(a), command("mode-split"), until(drawn, "2", timeout: 40), eval(size, "both"), eval(svg, "buttons"), eval(words, "doc"),
                    open(puml), until(drawn, "1", timeout: 40), eval(size, "file"), eval(words, "shown"),
                    ["op": "select", "range": [end, 0]], ["op": "type", "text": "this is no diagram\n"],
                    until(errors.replacingOccurrences(of: ".pic ", with: ""), "1", timeout: 40), eval(drawn, "kept"),
                    open(try file("x.mmd", mmd)), until(errors.replacingOccurrences(of: ".pic ", with: ""), "1", timeout: 40),
                    eval("document.querySelectorAll('.diagram').length", "colons")])
        let sizes = try value("both").trimmingCharacters(in: ["\""]).split(separator: ",")
        XCTAssertEqual(Set(sizes).count, 1, "\(sizes)")
        XCTAssertEqual(try value("file"), "\"\(sizes[0])\"")
        XCTAssertEqual(try value("buttons"), "2")
        XCTAssertFalse(try value("doc").contains("Показано"))
        XCTAssertFalse(try value("shown").contains("Показано"))
        XCTAssertEqual(try value("kept"), "1")
        XCTAssertEqual(try value("colons"), "1")
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), doc)
        XCTAssertEqual(try String(contentsOf: puml, encoding: .utf8), uml)
    }

    // FR-D8, FR-D9: in the formatted text such an image is an image, with its menu, or a frame with the reason.
    func testImagesInTheFormattedText() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc"), withIntermediateDirectories: true)
        _ = try file("doc/x.puml", "A -> B")
        _ = try file("outside.puml", "class Outside")
        let damaged = "https://www.plantuml.com/plantuml/png/!!!!", ink = "https://mermaid.ink/img/abc"
        let text = ["x.puml", encoded, damaged, "../outside.puml", ink].map { "![a](\($0))\n" }.joined(separator: "\n") + "\nend\n"
        let url = try file("doc/a.md", text)
        let end = (text as NSString).range(of: "end").location
        try launch([["op": "window-grow", "size": 400], open(url), command("mode-wysiwyg"), ["op": "select", "range": [end, 0]],
                    state("\"x.puml\":\"image", timeout: 40), state("\"\(encoded)\":\"image", timeout: 40),
                    state("\"../outside.puml\":\"frame+", timeout: 40), pause(500), md("shown"), ["op": "save"], pause(300)])
        let shown = try images("shown")
        let menu = "[Открыть крупно, Копировать картинку, Сохранить PNG…, Сохранить SVG…]"
        XCTAssertTrue(shown["x.puml"]?.contains(menu) == true, "\(shown)")
        XCTAssertTrue(shown[encoded]?.contains(menu) == true, "\(shown)")
        XCTAssertTrue(shown[damaged]?.contains("Адрес plantuml.com повреждён") == true, "\(shown)")
        XCTAssertTrue(shown[ink]?.contains("Загрузка отправит текст схемы на mermaid.ink") == true, "\(shown)")
        XCTAssertEqual(try requests("shown"), [])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    private func press(_ picture: String, _ how: String = "") -> [String: Any] { command("test-press-load", "\(picture)\n\(how)") }
    private let files = "Диаграмма подключает файлы не из папки документа:", web = "Диаграмма подключает файлы из интернета:"

    // FR-D24: a frame asks one question at a time, and its button is about what stands there. An address after a redirect is a new question.
    func testAFrameAsksOneQuestionAtATime() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc"), withIntermediateDirectories: true)
        let first = "https://example.com/t.puml", second = "https://example.org/moved.puml"
        _ = try file("doc/a.puml", "!include ../common.puml\n!include \(first)\nA -> B")
        let common = try file("common.puml", "class Common")
        let url = try file("doc/a.md", "x\n\n![](a.puml)\n")
        try launch([open(url), command("test-web", "\(first)\nmoved\n\(second)"), command("test-web", "\(second)\ntext\nclass Far"),
                    command("mode-wysiwyg"), state("\"a.puml\":\"frame+", timeout: 40), pause(300), md("files"),
                    press("a.puml"), pause(1500), md("web"), press("a.puml"), pause(1500), md("moved"),
                    press("a.puml"), pause(1500), state("\"a.puml\":\"image", timeout: 40), md("drawn")])
        let frames = try ["files", "web", "moved"].map { try XCTUnwrap(images($0)["a.puml"], $0) }
        XCTAssertTrue(frames[0].hasPrefix("frame+ \(files)\n") && frames[0].contains(common.lastPathComponent), frames[0])
        XCTAssertFalse(frames[0].contains("https:"), frames[0])
        XCTAssertEqual(try requests("files"), [])
        XCTAssertTrue(frames[1].hasPrefix("frame+ \(web)\n\(first) ("), frames[1])
        XCTAssertEqual(try requests("web"), [])
        XCTAssertTrue(frames[2].hasPrefix("frame+ \(web)\n\(second) ("), frames[2])
        XCTAssertEqual(try requests("moved"), [first])
        XCTAssertEqual(try requests("drawn"), [first, second])
    }

    // IVZH-347: the second click of a double click does not answer the question that has just come. One after a pause does.
    func testTheSecondClickOnAFrame() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc"), withIntermediateDirectories: true)
        let first = "https://example.com/t.puml", second = "https://example.org/moved.puml"
        _ = try file("doc/a.puml", "!include ../common.puml\n!include \(first)\nA -> B")
        _ = try file("common.puml", "class Common")
        try launch([open(try file("doc/a.md", "x\n\n![](a.puml)\n")), command("test-web", "\(first)\nmoved\n\(second)"),
                    command("test-web", "\(second)\ntext\nclass Far"), command("mode-wysiwyg"), state("\"a.puml\":\"frame+", timeout: 40),
                    press("a.puml", "double"), state("\"second\":1", timeout: 40), pause(1500), md("files"),
                    press("a.puml", "double"), state("\"second\":2", timeout: 40), pause(1500), md("web"),
                    press("a.puml"), state("\"a.puml\":\"image", timeout: 40), md("drawn")])
        XCTAssertEqual(try requests("files"), [])
        XCTAssertTrue(try XCTUnwrap(images("files")["a.puml"]).hasPrefix("frame+ \(web)\n\(first) ("))
        XCTAssertEqual(try requests("web"), [first])
        XCTAssertTrue(try XCTUnwrap(images("web")["a.puml"]).hasPrefix("frame+ \(web)\n\(second) ("))
        XCTAssertEqual(try requests("drawn"), [first, second])
    }

    // FR-D24: what a frame asks for after the press has not been seen.
    func testTheButtonOfAFrameIsAboutWhatWasSeen() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc"), withIntermediateDirectories: true)
        let seen = "https://example.com/seen.puml", unseen = "https://example.org/unseen.puml"
        _ = try file("doc/a.puml", "!include ../common.puml\nA -> B")
        _ = try file("doc/b.puml", "!include \(seen)\nA -> B")
        _ = try file("common.puml", "class Common")
        let url = try file("doc/a.md", "x\n\n![](a.puml)\n\n![](b.puml)\n")
        try launch([open(url), command("mode-wysiwyg"), state("\"a.puml\":\"frame+", timeout: 40), state("\"b.puml\":\"frame+", timeout: 40),
                    pause(300), press("a.puml", unseen), pause(500), md("files"), state("\"a.puml\":\"image", timeout: 40),
                    press("b.puml", unseen), pause(1000), md("web")])
        XCTAssertEqual(try requests("files"), [])
        XCTAssertEqual(try requests("web"), [seen])
    }

    // Pressed twice, a frame is answered once. "Load" of an ordinary image is for all images, and not for what diagrams include.
    func testAFrameAndImagesFromTheWeb() throws {
        let server = try CountingServer(answer: try png("", 200, 100))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc"), withIntermediateDirectories: true)
        let one = "http://127.0.0.1:\(server.port)/1.png", two = "http://127.0.0.1:\(server.port)/2.png"
        _ = try file("doc/a.puml", "!include ../common.puml\nA -> B")
        _ = try file("doc/b.puml", "!include https://example.com/t.puml\nA -> B")
        _ = try file("common.puml", "class Common")
        let url = try file("doc/a.md", "x\n\n![](a.puml)\n\n![](b.puml)\n\n![](\(one))\n\n![](\(two))\n")
        try launch([["op": "window-grow", "size": 300], open(url), command("mode-wysiwyg"), state("\"a.puml\":\"frame+", timeout: 40),
                    state("\"b.puml\":\"frame+", timeout: 40), state("1.png\":\"frame+"), state("2.png\":\"frame+"), pause(300),
                    press("a.puml", "twice"), state("\"a.puml\":\"image", timeout: 40), pause(1000), md("twice"),
                    ["op": "mark", "path": path("load")], press(one), state("1.png\":\"image"), state("2.png\":\"image"), pause(300), md("loaded")])
        for image in [one, two] { XCTAssertTrue(try XCTUnwrap(images("twice")[image]).hasPrefix("frame+"), image) }
        let load = try XCTUnwrap(Double(String(contentsOfFile: path("load"), encoding: .utf8)))
        XCTAssertEqual(server.times.filter { $0 < load }, [])
        XCTAssertGreaterThan(server.stop(), 0)
        XCTAssertTrue(try XCTUnwrap(images("loaded")["b.puml"]).hasPrefix("frame+ \(web)"))
        XCTAssertEqual(try requests("loaded"), [])
    }

    // All that a frame asks for is seen, wherever it stands and however wide the window is.
    func testAFrameShowsAllItAsksFor() throws {
        let address = { (i: Int) in "https://example.com/\(i)" + String(repeating: "W", count: 179) }
        let lists = ["one": 1, "ten": 10]
        for (name, count) in lists {
            _ = try file(name + ".puml", (0..<count).map { "!include \(address($0))\n" }.joined() + "A -> B")
        }
        let places = ["![](%)", "- item\n\n  ![](%)", "- a\n  - b\n    - c\n      - d\n\n        ![](%)", "> > ![](%)", "> - item\n>\n>   ![](%)"]
        var steps: [[String: Any]] = [["op": "window-grow", "size": 300]]
        var names: [(String, String)] = []
        for (i, place) in places.enumerated() {
            for picture in lists.keys.sorted() {
                steps.append(open(try file("\(i)\(picture).md", "x\n\n" + place.replacingOccurrences(of: "%", with: picture + ".puml") + "\n")))
                if i == 0, picture == "one" { steps.append(command("mode-wysiwyg")) }
                steps.append(state("\"\(picture).puml\":\"frame+", timeout: 40))
                for width in [420, 1000] {
                    steps += [["op": "window-width", "size": width], pause(250), md("\(i)\(picture)\(width)")]
                    names.append(("\(i)\(picture)\(width)", picture))
                }
            }
        }
        try launch(steps)
        for (name, picture) in names {
            let frame = try XCTUnwrap(images(name)[picture + ".puml"], name)
            XCTAssertTrue(frame.hasPrefix("frame+ \(web)\n\((0..<lists[picture]!).map(address).joined(separator: "\n")) ("), "\(name): \(frame)")
            XCTAssertFalse(frame.hasSuffix(" cut"), "\(name): \(frame.suffix(40))")
        }
    }
    private func measured(_ name: String) throws -> Int { try XCTUnwrap(json(name + ".md")["measured"] as? Int, name) }

    // IVZH-389: frames that ask the same are measured once, however many there are and whatever is typed.
    func testHeightsOfFramesAreRemembered() throws {
        _ = try file("a.puml", "!include https://example.com/t.puml\nA -> B")
        let url = try file("a.md", "x\n\n" + String(repeating: "![](a.puml)\n", count: 5000))
        try launch([["op": "window-width", "size": 800], open(url), command("mode-wysiwyg"), state("\"a.puml\":\"frame+", timeout: 60),
                    pause(1000), md("opened"), ["op": "select", "range": [1, 0]],
                    ["op": "type", "text": "twenty more letters.", "intervalMs": 30], pause(1000), md("typed"),
                    ["op": "window-width", "size": 700], pause(1000), md("narrow"),
                    ["op": "window-width", "size": 800], pause(1000), md("back"), ["op": "save"], pause(500)])
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).hasPrefix("xtwenty more letters.\n"))
        XCTAssertTrue(try XCTUnwrap(images("typed")["a.puml"]).hasPrefix("frame+ \(web)\n"))
        let opened = try measured("opened")
        XCTAssertGreaterThan(opened, 0)
        XCTAssertLessThanOrEqual(opened, 3)
        XCTAssertEqual(try measured("typed"), opened)
        // The heights for the old width are not kept.
        XCTAssertGreaterThan(try measured("narrow"), opened)
        XCTAssertGreaterThan(try measured("back"), try measured("narrow"))
        XCTAssertLessThanOrEqual(try measured("back"), opened + 6)
    }

    // IVZH-389: quotes and lists make many widths, and few of them are measured.
    func testFramesInListsAndQuotesAreMeasuredForFewWidths() throws {
        _ = try file("a.puml", "!include https://example.com/t.puml\nA -> B")
        var text = "x\n\n![](a.puml)\n\n"
        for quotes in 0...8 {
            let quote = String(repeating: "> ", count: quotes)
            // One list with an image in every item, each item inside the one before it.
            for item in 0..<16 {
                let indent = quote + String(repeating: "  ", count: item)
                text += "\(indent)- item\n\(quote)\n\(indent)  ![](a.puml)\n\(quote)\n"
            }
            text += "\n<!-- -->\n\n"
        }
        try launch([["op": "window-width", "size": 1000], open(try file("a.md", text)), command("mode-wysiwyg"),
                    state("\"a.puml\":\"frame+", timeout: 60), pause(1000), md("shown")])
        XCTAssertGreaterThan(try measured("shown"), 5)
        XCTAssertLessThanOrEqual(try measured("shown"), 25)
        XCTAssertFalse(try XCTUnwrap(images("shown")["a.puml"]).hasSuffix(" cut"))
    }

    private func heightOfText(_ text: String, width: Double) -> Double {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.lineBreakMode = .byCharWrapping
        label.maximumNumberOfLines = 0
        return (label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 1e6)).height.rounded(.up)).map(Double.init) ?? 0
    }

    // IVZH-389: a narrow frame has a place for all of its text too, or no button, and nothing changes while nothing is done.
    func testNarrowFramesInListsAndQuotes() throws {
        _ = try file("a.puml", "!include https://example.com/t.puml\nA -> B")
        let list = { (levels: Int) in
            (0..<levels).map { String(repeating: "  ", count: $0) + "- a\n" }.joined() + "\n" + String(repeating: "  ", count: levels) + "![](a.puml)\n"
        }
        let texts = [("quotes", String(repeating: "> ", count: 8) + "![](a.puml)\n"), ("list10", list(10)), ("list11", list(11))]
        let widths = [420, 428, 436, 444, 452, 460]
        // IVZH-391: in a narrower window there is no place for a letter next to the button.
        // IVZH-399: the scroller counts there even when it is hidden, or it would come and go with the button without end.
        let narrowest = ["quotes": 436, "list10": 436, "list11": 460]
        var steps: [[String: Any]] = []
        for (name, text) in texts {
            steps.append(open(try file("\(name).md", "x\n\n" + text)))
            if steps.count == 1 { steps.append(command("mode-wysiwyg")) }
            steps.append(state("\"a.puml\":\"frame+", timeout: 40))
            for width in widths {
                // On a busy machine a frame may need longer than the pause to say that it has no place.
                let settled = width >= (narrowest[name] ?? 0) ? "frame+" : "frame \(tooLong)"
                steps += [["op": "window-width", "size": width], pause(400), state("\"a.puml\":\"\(settled)", timeout: 40), md("\(name)\(width)"),
                          pause(400), md("\(name)\(width)later")]
            }
        }
        // Scrollers that lie above the text take no place from it, and there is a button in other widths then.
        try launch(steps, arguments: ["-AppleShowScrollBars", "Always"])
        for (name, _) in texts {
            // Among frames with a button, and among those without one: next to the button the same text has less place.
            var last = [true: Double.infinity, false: Double.infinity]
            for width in widths {
                let step = "\(name)\(width)"
                let frame = try XCTUnwrap(images(step)["a.puml"], step)
                let hasPlace = width >= (narrowest[name] ?? 0)
                XCTAssertTrue(frame.hasPrefix(hasPlace ? "frame+ \(web)\n" : "frame \(tooLong)\n\(web)\n"), "\(step): \(frame)")
                XCTAssertFalse(frame.hasSuffix(" cut"), "\(step): \(frame)")
                XCTAssertEqual(try images(step + "later")["a.puml"], frame, step)
                XCTAssertEqual(try measured(step + "later"), try measured(step), step)
                let size = try XCTUnwrap(frame.range(of: #"\([0-9.]+, [0-9.]+\)"#, options: .regularExpression), frame)
                let sides = frame[size].dropFirst().dropLast().components(separatedBy: ", ").compactMap(Double.init)
                let height = try XCTUnwrap(sides.last, frame)
                XCTAssertGreaterThan(height, 44, step)
                XCTAssertLessThanOrEqual(height, try XCTUnwrap(last[hasPlace]), "\(step): a wider window makes a higher frame")
                last[hasPlace] = height
                if !hasPlace {
                    // IVZH-399: without a button there is no empty place under the text. It is measured for up to an eighth less.
                    let room = (try XCTUnwrap(sides.first) - 21) * 7 / 8 - 1
                    XCTAssertLessThanOrEqual(height, heightOfText("\(tooLong)\n\(web)\nhttps://example.com/t.puml", width: room) + 4, step)
                    // And the frame is not lower than its text, which has all of the width but the sides.
                    let text = String(frame[..<size.lowerBound].dropFirst("frame ".count).dropLast())
                    XCTAssertGreaterThanOrEqual(height, heightOfText(text, width: try XCTUnwrap(sides.first) - 20) + 4, step)
                }
            }
        }
    }

    // IVZH-416: with a button the frame would be higher than znotes makes one, without it there is no empty place.
    func testAVeryLongListHasNoEmptyPlace() throws {
        let addresses = (10..<90).map { "https://example.com/\($0)" + String(repeating: "W", count: 178) }
        _ = try file("a.puml", addresses.map { "!include \($0)\n" }.joined() + "A -> B")
        let url = try file("a.md", "x\n\n![](a.puml)\n")
        // The text has another width with each kind of scrollers.
        for scrollers in ["Always", "WhenScrolling"] {
            try launch([["op": "window-grow", "size": 300], ["op": "window-width", "size": 420], open(url), command("mode-wysiwyg"),
                        state("\"a.puml\":\"frame \(tooLong)", timeout: 40), pause(500), md(scrollers), pause(500), md(scrollers + "later")],
                       arguments: ["-AppleShowScrollBars", scrollers])
            let frame = try XCTUnwrap(images(scrollers)["a.puml"], scrollers)
            XCTAssertEqual(try images(scrollers + "later")["a.puml"], frame, scrollers)
            XCTAssertFalse(frame.hasSuffix(" cut"), scrollers)
            let size = try XCTUnwrap(frame.range(of: #"\([0-9.]+, [0-9.]+\)"#, options: .regularExpression), scrollers)
            let sides = frame[size].dropFirst().dropLast().components(separatedBy: ", ").compactMap(Double.init)
            let text = String(frame[..<size.lowerBound].dropFirst("frame ".count).dropLast())
            XCTAssertTrue(text.contains(addresses[79]), scrollers)
            let height = try XCTUnwrap(sides.last)
            XCTAssertLessThan(height, 10_000, scrollers)
            // Neither an empty place under the text nor a frame lower than it: all of the width but the sides.
            XCTAssertEqual(height, heightOfText(text, width: try XCTUnwrap(sides.first) - 20) + 4, accuracy: 1, scrollers)
        }
    }

    // IVZH-389: the height of one question is not taken for the next one, nor that of one width for another.
    func testTheNextQuestionOfAFrameIsSeenWhole() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("doc"), withIntermediateDirectories: true)
        let addresses = (0..<10).map { "https://example.com/\($0)" + String(repeating: "W", count: 179) }
        _ = try file("doc/a.puml", "!include ../common.puml\n" + addresses.map { "!include \($0)\n" }.joined() + "A -> B")
        _ = try file("common.puml", "class Common")
        for (name, place) in [("plain", "![](a.puml)"), ("nested", "> - item\n>\n>   ![](a.puml)")] {
            let url = try file("doc/\(name).md", "x\n\n\(place)\n")
            try launch([["op": "window-grow", "size": 300], ["op": "window-width", "size": 1000], open(url), command("mode-wysiwyg"),
                        state("\"a.puml\":\"frame+", timeout: 40), pause(500), md("files"),
                        press("a.puml"), state(addresses[9], timeout: 40), pause(500), md("web"),
                        ["op": "window-width", "size": 420], pause(500), md("narrow"),
                        ["op": "window-width", "size": 1000], pause(500), md("wide")])
            XCTAssertTrue(try XCTUnwrap(images("files")["a.puml"]).hasPrefix("frame+ \(files)\n"), name)
            for step in ["web", "narrow", "wide"] {
                let frame = try XCTUnwrap(images(step)["a.puml"], step)
                XCTAssertTrue(frame.hasPrefix("frame+ \(web)\n\(addresses.joined(separator: "\n")) ("), "\(name), \(step): \(frame)")
                XCTAssertFalse(frame.hasSuffix(" cut"), "\(name), \(step): \(frame.suffix(40))")
            }
        }
    }

    private let tooLong = "Список слишком длинный и не виден здесь целиком, поэтому разрешить его нельзя. Попробуйте расширить окно."

    // IVZH-391: a frame has a button only when all of its question is seen.
    func testAFrameWithoutAPlaceForItsQuestionHasNoButton() throws {
        let many = (100..<200).map { "https://example.com/\($0)" + String(repeating: "W", count: 177) }, one = ["https://example.com/t.puml"]
        _ = try file("many.puml", many.map { "!include \($0)\n" }.joined() + "A -> B")
        _ = try file("one.puml", "!include \(one[0])\nA -> B")
        let list = (0..<11).map { String(repeating: "  ", count: $0) + "- a\n" }.joined() + "\n" + String(repeating: "  ", count: 11)
        for (picture, before, addresses) in [("many", "", many), ("one", list, one)] {
            let url = try file("\(picture).md", "x\n\n\(before)![](\(picture).puml)\n"), puml = picture + ".puml"
            try launch([["op": "window-grow", "size": 300], ["op": "window-width", "size": 420], open(url), command("mode-wysiwyg"),
                        state("\"\(puml)\":\"frame", timeout: 40), state(tooLong, timeout: 40), pause(500), md("narrow"), ["op": "snapshot", "path": path(picture + "-narrow.png")],
                        press(puml), pause(500), md("pressed"),
                        ["op": "window-width", "size": 1000], pause(500), state("\"\(puml)\":\"frame+", timeout: 40), md("wide"), ["op": "snapshot", "path": path(picture + "-wide.png")],
                        // The button is still there for a moment.
                        ["op": "window-width", "size": 420], press(puml), pause(500), state(tooLong, timeout: 40), md("at once"), press(puml), pause(500), md("again"),
                        ["op": "window-width", "size": 1000], pause(500), state("\"\(puml)\":\"frame+", timeout: 40), press(puml), pause(500), md("allowed")])
            let question = "\(web)\n\(addresses.joined(separator: "\n")) ("
            for step in ["narrow", "pressed", "at once", "again"] {
                let frame = try XCTUnwrap(images(step)[puml], step)
                XCTAssertTrue(frame.hasPrefix("frame \(tooLong)\n\(question)"), "\(picture), \(step): \(frame.prefix(300))")
                XCTAssertFalse(frame.hasSuffix(" cut"), "\(picture), \(step): the reason is not seen")
                XCTAssertEqual(try requests(step), [], "\(picture), \(step)")
            }
            let frame = try XCTUnwrap(images("wide")[puml])
            XCTAssertTrue(frame.hasPrefix("frame+ \(question)"), "\(picture): \(frame.prefix(300))")
            XCTAssertFalse(frame.hasSuffix(" cut"), picture)
            XCTAssertEqual(try requests("allowed").sorted(), addresses, picture)
        }
    }
}
