import Foundation
import XCTest

/// The CSV plugin (plugins/csv/build.sh) installed from its folder into the real app.
final class CSVE2ETests: XCTestCase {
    private var root: URL!
    private let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let id = "dev.znotes.csv"
    /// The toolbar of a CSV file.
    private let items = ["table", "delimiter", "header", "check", "previous", "next"]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-csv-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // MARK: The delimiter

    func testTheDelimiterIsFound() throws {
        let semicolon = try file("a.csv", "Иванов;1,5\nПетров;2,5\n"), line = try file("b.csv", "sep=|\na,b|c\n"), tsv = try file("c.tsv", "a,b\tc,d\n")
        try launch([
            install(), open(semicolon), checked(0, "semicolon"), ui("semicolon"),
            open(line), checked(0, "pipe"), ui("pipe"), command("check"), window("Замечаний нет", "pipe.window"), command("test-done"),
            open(tsv), checked(0, "tab"), command("check"), window("Замечаний нет", "tab.window"), command("test-done"),
        ])
        XCTAssertEqual(try toolbar("semicolon"), items)
        XCTAssertEqual(try json("semicolon")["status"] as? String, "Столбец 1, Иванов")
        XCTAssertTrue(try window("pipe.window")[1].contains("Разделитель: вертикальная черта (|)\nПереводы строк: LF\nЗаписей: 1, столбцов: 2"))
        XCTAssertTrue(try window("tab.window")[1].contains("Разделитель: табуляция (Tab)\nПереводы строк: LF\nЗаписей: 1, столбцов: 2"))
    }

    /// The choice is kept, and the text is not touched by it.
    func testTheChosenDelimiterAfterARestart() throws {
        let csv = try file("a.csv", "a,b;c\n1,2\n")
        try launch([
            install(), open(csv), checked(0, "comma"),
            ["op": "toolbarClick", "name": "delimiter", "index": 2], checked(1, "semicolon"), ui("chosen"),
            command("check"), window("точка с запятой"), command("test-done"), sessionWritten,
        ])
        try launch([open(csv), checked(1, "semicolon"), ui("restarted"), command("check"), window("точка с запятой"), command("test-done"),
                    command("delimiter-0"), checked(0, "comma"), ui("auto")])
        for name in ["chosen", "restarted"] {
            XCTAssertEqual(try selected("delimiter", name), 2, name)
            XCTAssertEqual(try json(name)["text"] as? String, "a,b;c\n1,2\n")
            XCTAssertEqual(try json(name)["dirty"] as? Bool, false)
        }
        XCTAssertEqual(try selected("delimiter", "auto"), 0)
    }

    func testTextPutIntoAnEmptyTab() throws {
        let csv = try file("a.csv", "")
        try launch([install(), open(csv), checked(0, "comma"), type("a;b\nc;d\n"), checked(0, "semicolon")])
    }

    // MARK: The check

    func testWarningsAndErrors() throws {
        let cases: [(String, String, String?)] = [
            ("a,b\r\n\"x\ny\",2\r\n3,4\r\n", "comma", nil),
            ("a,b,c\n\"x\ny\",2,3\n4,5\n", "comma", "Предупреждение: число полей — 2, а обычно их 3 (строка 4, запись 3, столбец 2)"),
            ("a,b\r\n1,2\n3,4\r\n5,6\r\n", "comma", "Предупреждение: перевод строки LF, а обычно CRLF (строка 2, запись 2, столбец 2)"),
            ("a,b\n\nc,d\n", "comma", "Предупреждение: пустая строка (строка 2, запись 2, столбец 1)"),
            ("a, \"b\"\n", "comma", "Предупреждение: пробел перед кавычкой, поэтому кавычки — часть значения (строка 1, запись 1, столбец 2)"),
            ("a,b\n\"a\"x,b\n", "comma", "Ошибка: лишние символы после закрывающей кавычки (строка 2, запись 2, столбец 1)"),
            ("a,b\n1,\"b\n3,4\n", "comma", "Ошибка: кавычка не закрыта (строка 2, запись 2, столбец 2)"),
        ]
        var steps = [install()]
        for (i, (text, delimiter, want)) in cases.enumerated() {
            let csv = try file("\(i).csv", text)
            steps += [open(csv), checked(want == nil ? 0 : 1, delimiter), ui("\(i)")]
            if i >= 5 { steps += [command("check"), window("Ошибок: 1"), command("test-done"), ui("\(i).cursor")] }
        }
        try launch(steps)
        for (i, (_, _, want)) in cases.enumerated() {
            let status = try XCTUnwrap(json("\(i)")["status"] as? String)
            if let want { XCTAssertTrue(status.components(separatedBy: " · ").contains(want), "\(i): \(status)") } else { XCTAssertEqual(status, "Столбец 1, a") }
        }
        XCTAssertEqual(try json("5.cursor")["selection"] as? [Int], [7, 0])
        XCTAssertEqual(try json("6.cursor")["selection"] as? [Int], [6, 0], "the quote that is not closed")
    }

    func testNamesOfColumns() throws {
        let csv = try file("a.csv", "id,,id\n1,2,3\n")
        try launch([
            install(), open(csv), checked(2, "comma"), command("check"), window("Ошибок: 0, предупреждений: 2", "with"), command("test-done"),
            ["op": "toolbarClick", "name": "header"], checked(0, "comma"),
            command("check"), window("Замечаний нет"), command("test-done"), sessionWritten,
        ])
        try launch([open(csv), checked(0, "comma"), ui("restarted"), command("next"), pause(100), ui("next")])
        XCTAssertTrue(try window("with")[1].hasSuffix("\n\nПредупреждение: у столбца нет названия (строка 1, запись 1, столбец 2)"))
        XCTAssertEqual(try json("restarted")["status"] as? String, "Столбец 2", "no names")
        XCTAssertEqual(try json("next")["status"] as? String, "Замечаний нет · Столбец 2")
    }

    func testTheResultOfAGoodFile() throws {
        let csv = try file("a.csv", "a;b\n1;2")
        try launch([install(), open(csv), checked(0, "semicolon"), command("check"), window("Замечаний нет", "good"), command("test-done"),
                    window("\"window\":[]"), ["op": "pluginSettings", "name": id, "text": "{}"]])
        XCTAssertEqual(try window("good"), [
            "Замечаний нет", "Разделитель: точка с запятой (;)\nПереводы строк: LF\nЗаписей: 2, столбцов: 2", "Готово",
        ])
    }

    /// Without a mouse: VoiceOver is told where the cursor has come to.
    func testGoingThroughTheIssues() throws {
        let csv = try file("a.csv", "a,b\n1\n2,3\n4\n5,6\n7\n8,9\n")
        try launch([
            install(), open(csv), checked(3, "comma"), ["op": "select", "range": [4, 0]],
            command("next"), pause(100), ui("second"), command("next"), pause(100), ui("third"),
            command("previous"), pause(100), ui("back"), command("test-state", path("state")),
        ])
        XCTAssertEqual(try ["second", "third", "back"].map { try json($0)["selection"] as? [Int] }, [[10, 0], [16, 0], [10, 0]])
        XCTAssertEqual((try json("back")["status"] as? String), "Предупреждение: число полей — 1, а обычно их 2 (строка 4, запись 4, столбец 1) · Столбец 1, a")
        let announced = try XCTUnwrap(json("state")["announced"] as? [String])
        XCTAssertEqual(announced, [4, 6, 4].map { "Предупреждение: число полей — 1, а обычно их 2 (строка \($0), запись \($0), столбец 1)" })
    }

    func testTypingAndUndo() throws {
        let csv = try file("a.csv", "a,b\n1,2\n3,4\n")
        try launch([
            install(), open(csv), checked(0, "comma"), ["op": "select", "range": [7, 0]],
            type(",5"), checked(1, "comma"), ui("typed"),
            ["op": "system-key", "name": "cmd+z"], checked(0, "comma"), ui("undone"),
        ])
        XCTAssertEqual(try json("typed")["status"] as? String, "Предупреждение: число полей — 3, а обычно их 2 (строка 2, запись 2, столбец 3) · Столбец 3")
        XCTAssertEqual(try json("undone")["status"] as? String, "Столбец 2, b")
        XCTAssertEqual(try json("undone")["text"] as? String, "a,b\n1,2\n3,4\n")
    }

    func testWithoutChecksWhileTyping() throws {
        let csv = try file("a.csv", "a,b\n1\n2,3\n")
        try launch([
            install(), open(csv), checked(1, "comma"), ["op": "pluginSettings", "name": id, "text": "{\"check_typing\": false}"], pause(100), ui("off"),
            type("x"), checked(0, "comma"), ui("typed"),
            command("check"), window("Ошибок: 0, предупреждений: 1"), command("test-done"), ui("checked"),
        ])
        for name in ["off", "typed"] { XCTAssertEqual(try json(name)["status"] as? String, name == "off" ? "Столбец 1, a" : "Столбец 1, xa") }
        XCTAssertEqual(try json("checked")["selection"] as? [Int], [5, 0])
    }

    func testTheColumnOfTheCursor() throws {
        let csv = try file("a.csv", "id;name\n1;\"a;\nb\"\n2;c\n")
        try launch([install(), open(csv), checked(0, "semicolon")] + [4, 14, 16, 17, 20].flatMap {
            [["op": "select", "range": [$0, 0]], pause(100), ui("at\($0)")]
        })
        for (at, want) in [(4, "2, name"), (14, "2, name"), (16, "2, name"), (17, "1, id"), (20, "2, name")] {
            XCTAssertEqual(try json("at\(at)")["status"] as? String, "Столбец " + want, "\(at)")
        }
    }

    // MARK: Colors of the columns

    /// The command is about one tab, the setting about all the others; neither touches the file.
    func testColorsAreTurnedOffAndOn() throws {
        let text = "a,b,c\n1,2,3\n", csv = try file("a.csv", text), other = try file("b.csv", text), txt = try file("a.txt", text)
        let off = ["op": "pluginSettings", "name": id, "text": "{\"color_columns\": false}"]
        for theme in [1, 2] {
            try? FileManager.default.removeItem(atPath: path("support"))
            try launch([
                ["op": "theme", "index": theme], install(), open(csv), checked(0, "comma"), colored(4), ui("on"),
                command("colors"), colored(0), ui("off"), sessionWritten,
            ])
            try launch([
                open(csv), checked(0, "comma"), colored(0), open(other), checked(0, "comma"), colored(4),
                off, colored(0), command("colors"), colored(4), command("colors"), colored(0),
                open(csv), command("colors"), colored(4), ui("again"),
                open(txt), command("colors"), has("status", "только в файлах .csv и .tsv"),
            ])
            XCTAssertTrue(try XCTUnwrap(json("off")["status"] as? String).hasPrefix("Раскраска столбцов выключена"))
            XCTAssertTrue(try menu("on").contains("Раскрасить столбцы"))
            for name in ["on", "off", "again"] {
                XCTAssertEqual(try json(name)["text"] as? String, text, name)
                XCTAssertEqual(try json(name)["dirty"] as? Bool, false, name)
            }
            XCTAssertEqual(try Data(contentsOf: csv), Data(text.utf8))
        }
    }

    /// From the end of a large file back to its start; the table comes and goes; another delimiter gives other columns.
    func testColorsOfWhatIsSeen() throws {
        let csv = try file("a.csv", String(repeating: "a,b,c;d\n", count: 50_000))
        try launch([
            install(), open(csv), checked(0, "semicolon"), state("\"colored\":", "top"), press("cmd+down"), pause(200), command("test-state", path("bottom")),
            command("table"), table(49_999, 2), command("delimiter-1"), checked(0, "comma"), command("table"), state("\"table\":null"), pause(200),
            command("test-state", path("changed")), press("cmd+up"), pause(200), command("test-state", path("back")),
        ])
        for name in ["top", "bottom", "changed", "back"] {
            let colored = try XCTUnwrap(json(name)["colored"] as? Int, name)
            XCTAssertTrue((10...2000).contains(colored), "\(name): \(colored)")
        }
    }

    // MARK: The change of the delimiter

    /// CRLF, a BOM and quotes stay, undo and redo bring the delimiter back with the text.
    func testTheDelimiterIsChangedUndoneAndRedone() throws {
        let before = "a;\"x;y\";1,5;\"q\"\"\"\r\n", after = "a,\"x;y\",\"1,5\",\"q\"\"\"\r\n"
        let csv = try file("a.csv", "\u{FEFF}" + before)
        try launch([
            install(), open(csv), checked(0, "semicolon"), command("convert"), window("Сменить разделитель CSV", "ask"), command("test-done"),
            checked(0, "comma"), ui("changed"), ["op": "system-key", "name": "cmd+s"], pause(500),
            ["op": "system-key", "name": "cmd+z"], checked(0, "semicolon"), ui("undone"),
            ["op": "system-key", "name": "cmd+shift+z"], checked(0, "comma"), ui("redone"),
        ])
        XCTAssertEqual(try window("ask"), ["Сменить разделитель CSV", "", "точка с запятой (;)", "запятая (,)", "Сменить", "Отмена"])
        XCTAssertEqual(try json("changed")["text"] as? String, after)
        XCTAssertTrue(try XCTUnwrap(json("changed")["status"] as? String).hasPrefix("Разделитель изменён. Заменено разделителей: 3, взято в кавычки полей: 1"))
        XCTAssertEqual(try Data(contentsOf: csv), Data(("\u{FEFF}" + after).utf8))
        XCTAssertEqual(try json("undone")["text"] as? String, before)
        XCTAssertEqual(try json("redone")["text"] as? String, after)
    }

    /// A line feed in a cell of a file with CRLF is not turned into CRLF; the cursor stays in its field.
    func testBreaksInsideCellsAreKept() throws {
        let csv = try file("a.csv", "a;b\r\n\"1\n2\";x,y\r\n3;4\r\n")
        try launch([
            install(), open(csv), checked(0, "semicolon"), ["op": "select", "range": [11, 0]], command("convert"), command("test-done"),
            checked(0, "comma"), ui("changed"),
        ])
        XCTAssertEqual(try json("changed")["text"] as? String, "a,b\r\n\"1\n2\",\"x,y\"\r\n3,4\r\n")
        XCTAssertEqual(try json("changed")["selection"] as? [Int], [12, 0], "before the x")
    }

    func testAnErrorStopsTheChange() throws {
        let text = "a;b\n1;2\n3;\"c\n", csv = try file("a.csv", text)
        try launch([
            install(), open(csv), checked(1, "semicolon"), command("convert"), command("test-done"),
            window("Разделитель не изменён", "refused"), command("test-done"), pause(100), ui("after"),
        ])
        XCTAssertEqual(try window("refused").prefix(2), ["Разделитель не изменён", "Ошибка: кавычка не закрыта (строка 3, запись 3, столбец 2)"])
        XCTAssertEqual(try json("after")["text"] as? String, text)
        XCTAssertEqual(try json("after")["dirty"] as? Bool, false)
        XCTAssertEqual(try json("after")["selection"] as? [Int], [10, 0])
    }

    /// Only the selection changes, and the file is read as before.
    func testTheDelimiterOfASelection() throws {
        let csv = try file("a.csv", "a,b\n1,2\n3,4\n5,6\n7,8\n")
        try launch([
            install(), open(csv), checked(0, "comma"), ["op": "select", "range": [4, 12]], command("convert"),
            window("Сменить разделитель CSV", "ask"), command("test-done"), checked(2, "comma"), ui("changed"),
            ["op": "system-key", "name": "cmd+z"], checked(0, "comma"), ui("undone"),
        ])
        XCTAssertEqual(try window("ask")[1], "Только в выделенном фрагменте.")
        XCTAssertEqual(try json("changed")["text"] as? String, "a,b\n1;2\n3;4\n5;6\n7,8\n")
        XCTAssertEqual(try json("changed")["selection"] as? [Int], [4, 12])
        XCTAssertEqual(try selected("delimiter", "changed"), 1, "chosen now")
        XCTAssertEqual(try selected("delimiter", "undone"), 0, "found by itself, as before")
    }

    /// Only a match of the search can begin between the CR and the LF of a CRLF. That CRLF stays when the lone LFs of the
    /// selection are few, and when they are so many that they go into the edit.
    func testASelectionThatBeginsInsideACRLF() throws {
        for (name, rows) in [("few", 3), ("many", 10_001)] {
            let head = "a;b\r", part = "\n" + String(repeating: "c;d\n", count: rows)
            let csv = try file("\(name).csv", head + part)
            let length = (part as NSString).length
            try launch([
                install(), open(csv), checked(1, "semicolon"),
                ["op": "find", "path": "(?<=\\r)\\n[\\s\\S]*", "flags": ["regex"]], pause(300),
                ["op": "action", "name": "findNext:"], pause(500), ui("\(name).found"),
                command("convert"), command("test-done"), has("status", "Разделитель изменён"), ui("\(name).changed"),
                ["op": "save"], pause(500), ["op": "system-key", "name": "cmd+z"], pause(300), ui("\(name).undone"),
            ])
            XCTAssertEqual(try json("\(name).found")["selection"] as? [Int], [4, length], name)
            let want = head + part.replacingOccurrences(of: ";", with: ",")
            XCTAssertEqual(Data(try XCTUnwrap(json("\(name).changed")["text"] as? String).utf8), Data(want.utf8), name)
            XCTAssertEqual(try Data(contentsOf: csv), Data(want.utf8), name)
            XCTAssertEqual(Data(try XCTUnwrap(json("\(name).undone")["text"] as? String).utf8), Data((head + part).utf8), name)
        }
    }

    func testTheLineOfExcelGetsTheNewDelimiter() throws {
        let csv = try file("a.csv", "sep=;\na\"b,c;d\n")
        try launch([install(), open(csv), checked(1, "semicolon"), command("convert"), command("test-done"), checked(0, "comma"), ui("changed")])
        XCTAssertEqual(try json("changed")["text"] as? String, "sep=,\n\"a\"\"b,c\",d\n")
    }

    /// In another file the delimiter of the selection is found in it.
    func testASelectionInAnotherFileGetsTabs() throws {
        let txt = try file("a.txt", "x|y\n\na|b\nc|d\n\nz|z\n")
        try launch([
            install(), open(txt), ["op": "select", "range": [5, 8]], command("convert"), window("Сменить разделитель CSV", "ask"),
            command("test-convert", nil, "3,2"), has("status", "Разделитель изменён"), ui("changed"),
        ])
        XCTAssertEqual(try window("ask")[2], "вертикальная черта (|)")
        XCTAssertEqual(try json("changed")["text"] as? String, "x|y\n\na\tb\nc\td\n\nz|z\n")
    }

    func testAnEditDuringTheChange() throws {
        let text = String(repeating: "text;1;2;3\n", count: 200_000), csv = try file("a.csv", text)
        try launch([
            install(), open(csv), checked(0, "semicolon"), command("test-slow", "400"), command("convert"), command("test-done"),
            has("status", "Смена разделителя CSV: "), ui("busy"), type("x"), pause(100), ui("edited"),
            command("convert"), command("test-done"), has("status", "Смена разделителя CSV: "), ["op": "toolbarClick", "name": "stop"], pause(100), ui("stopped"),
        ])
        XCTAssertEqual(try toolbar("busy").first, "stop")
        for name in ["edited", "stopped"] { XCTAssertEqual(try json(name)["text"] as? String, "x" + text, name) }
        XCTAssertTrue(try XCTUnwrap(json("edited")["status"] as? String).hasPrefix("Текст изменился, разделитель не изменён"))
        XCTAssertTrue(try XCTUnwrap(json("stopped")["status"] as? String).hasPrefix("Смена разделителя CSV отменена"))
    }

    /// The check that waits for a pause in typing is not lost when the change is refused.
    func testTheCheckComesBackAfterARefusal() throws {
        let csv = try file("a.csv", "a;b\n1;2\n3;\"c\n")
        try launch([
            install(), open(csv), checked(1, "semicolon"), command("test-slow", "400"), ["op": "select", "range": [7, 0]], type(";x"),
            command("convert"), command("test-done"), window("Разделитель не изменён"), command("test-done"),
            command("test-slow", "0"), checked(2, "semicolon"),
        ])
    }

    func testTheSameDelimiterChangesNothing() throws {
        let csv = try file("a.csv", "a;b\n1;2\n")
        try launch([
            install(), open(csv), checked(0, "semicolon"), command("convert"), command("test-convert", nil, "1,1"),
            has("status", "Менять нечего"), ui("after"),
        ])
        XCTAssertEqual(try json("after")["dirty"] as? Bool, false)
    }

    /// The text does not have the delimiter it is to be changed from: it is read as before, also in a table and in a selection.
    func testADelimiterThatIsNotInTheTextChangesNothing() throws {
        let text = "a;b\n1;2\n3;4\n", csv = try file("a.csv", text)
        let change = [command("convert"), command("test-convert", nil, "0,3"), has("status", "Менять нечего: разделителя, выбранного в «Из», в тексте нет")]
        try launch([install(), open(csv), checked(0, "semicolon")] + change + [checked(0, "semicolon"), ui("whole"),
            ["op": "select", "range": [4, 4]]] + change + [checked(0, "semicolon"), ui("part"),
            command("table"), table(2, 2)] + change + [checked(0, "semicolon"), table(2, 2), ui("table")])
        for name in ["whole", "part", "table"] {
            XCTAssertEqual(try json(name)["text"] as? String, text, name)
            XCTAssertEqual(try json(name)["dirty"] as? Bool, false, name)
            XCTAssertEqual(try selected("delimiter", name), 0, "\(name): found by itself, as before")
        }
        XCTAssertEqual(try json("part")["selection"] as? [Int], [4, 4])
        XCTAssertEqual(try cover("table"), "table")
    }

    /// The line of Excel stays too, also when the new delimiter is the chosen one.
    func testTheLineOfExcelStaysWhenTheDelimiterIsNotInTheText() throws {
        let text = "sep=;\na;b\n1;2\n"
        var steps = [install()]
        for (name, choice) in [("other", "0,3"), ("same", "0,0")] {
            steps += [open(try file("\(name).csv", text)), checked(0, "semicolon"), command("convert"), command("test-convert", nil, choice),
                      has("status", "Менять нечего: разделителя, выбранного в «Из», в тексте нет"), checked(0, "semicolon"), ui(name)]
        }
        try launch(steps)
        for name in ["other", "same"] {
            XCTAssertEqual(try json(name)["text"] as? String, text, name)
            XCTAssertEqual(try json(name)["dirty"] as? Bool, false, name)
            XCTAssertEqual(try selected("delimiter", name), 0, "\(name): found by itself, as before")
        }
    }

    /// znotes does not take the edit: the check and the reading for the table that waited for it come back.
    func testTheCheckAndTheTableComeBackWhenTheEditIsRefused() throws {
        let csv = try file("a.csv", "a;b\n1;2\n3;4\n")
        let refused = [command("convert"), command("test-refuse"), command("test-done"), has("status", "Сменить разделитель CSV не удалось"), command("test-slow", "0")]
        try launch([install(), open(csv), checked(0, "semicolon"), command("test-slow", "400"), ["op": "select", "range": [7, 0]], type(";x")]
            + refused + [checked(1, "semicolon"), command("table"), table(2, 3), command("test-slow", "400"), ["op": "system-key", "name": "cmd+z"]]
            + refused + [checked(0, "semicolon"), table(2, 2), ui("after")])
        XCTAssertEqual(try json("after")["text"] as? String, "a;b\n1;2\n3;4\n")
        XCTAssertEqual(try cover("after"), "table")
    }

    // MARK: The change of the delimiter under a table

    func testTheTableOfTheFileFollowsTheChange() throws {
        let before = "a;b\n1;2\n", csv = try file("a.csv", before)
        try launch([
            install(), open(csv), checked(0, "semicolon"), command("table"), table(1, 2), command("convert"),
            window("Сменить разделитель CSV", "ask"), command("test-done"), checked(0, "comma"), table(1, 2), ui("changed"),
            ["op": "system-key", "name": "cmd+z"], checked(0, "semicolon"), table(1, 2), ui("undone"),
        ])
        XCTAssertEqual(try window("ask")[2], "точка с запятой (;)")
        XCTAssertEqual(try json("changed")["text"] as? String, "a,b\n1,2\n")
        XCTAssertEqual(try json("undone")["text"] as? String, before)
        for name in ["changed", "undone"] { XCTAssertEqual(try cover(name), "table", name) }
    }

    /// The change takes the part that the table shows, read as the table reads it, and the table of a part goes away.
    func testTheChangeUnderATableOfAPart() throws {
        let csv = try file("a.csv", "a,b\n1,2\n3,4\nx|y\nz|w\nc,d\n")
        try launch([
            install(), open(csv), checked(2, "comma"), ["op": "select", "range": [12, 8]], command("table-part"), state("\"ready\":true,\"part\":true"),
            command("delimiter-4"), table(2, 2, ofPart: true), ["op": "select", "range": [0, 0]], pause(100),
            command("convert"), window("Сменить разделитель CSV", "ask"), command("test-done"), state("\"table\":null"),
            has("status", "Разделитель изменён"), ui("changed"),
        ])
        XCTAssertEqual(try window("ask")[1], "Только в выделенном фрагменте.")
        XCTAssertEqual(try window("ask")[2], "вертикальная черта (|)")
        XCTAssertEqual(try json("changed")["text"] as? String, "a,b\n1,2\n3,4\nx,y\nz,w\nc,d\n")
        XCTAssertEqual(try cover("changed"), "")
    }

    /// The error is shown in the text, not under the table.
    func testARefusalClosesTheTable() throws {
        let csv = try file("a.csv", "a;b\n1;2\n3;\"c\n")
        try launch([
            install(), open(csv), checked(1, "semicolon"), command("table"), state("\"ready\":true"), command("convert"), command("test-done"),
            window("Разделитель не изменён"), command("test-done"), pause(100), ui("after"),
        ])
        XCTAssertEqual(try cover("after"), "")
        XCTAssertEqual(try json("after")["selection"] as? [Int], [10, 0])
    }

    func testAStoppedChangeLeavesTheTable() throws {
        let text = String(repeating: "text;1;2;3\n", count: 200_000), csv = try file("a.csv", text)
        try launch([
            install(), open(csv), checked(0, "semicolon"), command("table"), table(199_999, 4), command("test-slow", "400"),
            command("convert"), command("test-done"), has("status", "Смена разделителя CSV: "),
            ["op": "toolbarClick", "name": "stop"], pause(100), ui("stopped"),
        ])
        XCTAssertEqual(try cover("stopped"), "table")
        XCTAssertEqual(try json("stopped")["text"] as? String, text)
    }

    // MARK: Other files

    /// A part of a text file: nothing is shown before the command, and only the selection is checked.
    func testASelectionInAnotherFile() throws {
        let before = "Письмо, «\"» и текст\n\n", part = "a;b\n1;2\n3;4\n"
        let txt = try file("a.txt", before + part + "Конец, \"\n")
        try launch([
            install(), open(txt), pause(700), ui("before"),
            ["op": "select", "range": [before.utf16.count, part.utf16.count]], command("check"), window("Замечаний нет", "good"),
            ui("after"), command("test-again", "1"), window("запятая (,)\",\"Готово", "comma"), command("test-done"), pause(100), ui("end"),
        ])
        for name in ["before", "after", "end"] {
            XCTAssertEqual(try toolbar(name), [], name)
            XCTAssertEqual(try json(name)["status"] as? String, "", name)
        }
        XCTAssertEqual(try window("good"), [
            "Замечаний нет", "Проверен выделенный фрагмент.\nРазделитель: точка с запятой (;)\nПереводы строк: LF\nЗаписей: 3, столбцов: 2",
            "авто", "Готово", "Проверить снова",
        ])
        XCTAssertTrue(try window("comma")[1].contains("Разделитель: запятая (,)\nПереводы строк: LF\nЗаписей: 3, столбцов: 1"))
        XCTAssertEqual(try json("end")["dirty"] as? Bool, false)
    }

    /// The lines of the file, not of the selection.
    func testAnIssueInASelection() throws {
        let csv = try file("a.csv", "a;b\n1;2\n3\n4;5\n")
        try launch([
            install(), open(csv), checked(1, "semicolon"), ["op": "select", "range": [4, 10]], command("check"),
            window("предупреждений: 1", "part"), command("test-done"), pause(100), ui("cursor"),
        ])
        XCTAssertTrue(try window("part")[1].hasSuffix("Предупреждение: число полей — 1, а обычно их 2 (строка 3, запись 2, столбец 1)"))
        XCTAssertEqual(try json("cursor")["selection"] as? [Int], [8, 0])
    }

    /// The result of a part does not hide what is known about the rest of the file.
    func testIssuesOfTheFileAfterACheckOfASelection() throws {
        let csv = try file("a.csv", "a;b\n1\n2;3\n4;5\n6\n7;8\n")
        func at(_ name: String) -> [[String: Any]] { [["op": "select", "range": [14, 0]], pause(100), ui(name)] }
        func checkPart(_ range: [Int], _ want: String) -> [[String: Any]] {
            [["op": "select", "range": range], command("check"), window(want), command("test-done"), pause(100)]
        }
        // Step by step: Swift 6.1 does not type-check the sum of these arrays in reasonable time.
        var steps: [[String: Any]] = [install(), open(csv), checked(2, "semicolon")]
        steps += at("before")
        steps += checkPart([6, 8], "Замечаний нет")
        steps += at("after")
        steps += [["op": "select", "range": [6, 0]], command("next"), pause(100), ui("next"), command("next"), pause(100), ui("first")]
        steps += checkPart([4, 10], "предупреждений: 1")
        steps += at("bad")
        try launch(steps)
        let want = "Предупреждение: число полей — 1, а обычно их 2 (строка 5, запись 5, столбец 1) · Столбец 1, a"
        for name in ["before", "after", "next", "bad"] {
            XCTAssertEqual(try json(name)["status"] as? String, want, name)
            XCTAssertEqual(try json(name)["selection"] as? [Int], [14, 0], name)
        }
        XCTAssertEqual(try json("first")["selection"] as? [Int], [4, 0])
    }

    /// Nothing is known about the file: it is not called good because a part of it is.
    func testNextIssueAfterACheckOfASelectionWithoutChecksWhileTyping() throws {
        let csv = try file("a.csv", "a;b\n1;2\n3\n4;5\n")
        try launch([
            install(), ["op": "pluginSettings", "name": id, "text": "{\"check_typing\": false}"], open(csv), checked(0, "semicolon"),
            ["op": "select", "range": [0, 8]], command("check"), window("Замечаний нет"), command("test-done"), pause(100),
            command("next"), window("предупреждений: 1"), command("test-done"), pause(100), ui("next"),
        ])
        XCTAssertEqual(try json("next")["selection"] as? [Int], [8, 0])
    }

    /// The delimiter of the text before is not that of the new one.
    func testASelectionInAReplacedText() throws {
        let csv = try file("a.csv", "a,b\n1,2\n")
        try launch([
            install(), open(csv), checked(0, "comma"), ["op": "select", "range": [0, 8]], type("x;y\n1;2\n3;4\n"),
            ["op": "select", "range": [4, 8]], command("check"), window("Замечаний нет", "part"), command("test-done"),
        ])
        XCTAssertTrue(try window("part")[1].contains("Разделитель: точка с запятой (;)\nПереводы строк: LF\nЗаписей: 2, столбцов: 2"))
    }

    /// znotes sends no event about it when a command has already brought the plugin into the tab.
    func testARenameInTheTree() throws {
        let txt = try file("a.txt", "a;b\n1\n2;3\n")
        try launch([
            install(), open(txt), command("next"), window("предупреждений: 1"), command("test-done"), pause(100), ui("txt"),
            ["op": "tree-toggle"], ["op": "tree-wait", "path": txt.path], ["op": "tree-rename", "path": txt.path, "text": "a.csv"],
            ["op": "tree-wait", "path": path("a.csv"), "name": "open"], ["op": "select", "range": [0, 0]], checked(1, "semicolon"),
            has("status", "Столбец 1, a · Предупреждение"), ui("csv"),
        ])
        XCTAssertEqual(try toolbar("txt"), [])
        XCTAssertEqual(try toolbar("csv").count, items.count)
    }

    /// The check of the selection replaces the one that waits for a pause in typing, but does not cancel it for good.
    func testASelectionRightAfterAnEdit() throws {
        let csv = try file("a.csv", "a;b\n1;2\n3;4\n")
        try launch([
            install(), open(csv), checked(0, "semicolon"), ["op": "select", "range": [3, 0]], type(";c"),
            ["op": "select", "range": [6, 8]], command("check"), window("Замечаний нет", "part"), command("test-done"),
            has("status", "число полей — 3, а обычно их 2"),
        ])
        XCTAssertTrue(try window("part")[1].hasPrefix("Проверен выделенный фрагмент."))
    }

    func testSaveAsGivesAndTakesTheButtons() throws {
        let txt = try file("a.txt", "a;b\n1;2\n")
        try launch([
            install(), open(txt), pause(300), ["op": "save-as", "path": path("b.csv")], checked(0, "semicolon"), ui("csv"),
            ["op": "save-as", "path": path("c.txt")], pause(700), ui("txt"),
        ])
        XCTAssertEqual(try toolbar("csv").count, items.count)
        XCTAssertEqual(try toolbar("txt"), [])
        XCTAssertEqual(try json("txt")["status"] as? String, "")
    }

    // MARK: Long work

    func testALongCheckIsStopped() throws {
        let row = "text;1;2;3\n", csv = try file("a.csv", String(repeating: row, count: 200_000)), txt = try file("b.txt", String(repeating: row, count: 200_000))
        try launch([
            install(), open(csv), checked(0, "semicolon"), command("test-slow", "400"), command("check"),
            has("status", "Проверка CSV: "), ui("busy"), ["op": "toolbarClick", "name": "stop"], pause(100), ui("stopped"),
            command("check"), has("status", "Проверка CSV: "), type("x"), pause(50), ui("edited"),
            open(txt), pause(200), command("check"), has("status", "Проверка CSV: "), ui("txt"), command("stop"), pause(100), ui("txt.stopped"),
        ])
        XCTAssertEqual(try toolbar("busy").first, "stop")
        XCTAssertEqual(try toolbar("stopped"), items)
        XCTAssertEqual(try json("stopped")["status"] as? String, "Проверка CSV остановлена · Столбец 1, text")
        XCTAssertTrue(try XCTUnwrap(json("edited")["status"] as? String).hasPrefix("Текст изменился, проверка CSV остановлена"))
        XCTAssertFalse(try toolbar("edited").contains("stop"))
        XCTAssertEqual(try toolbar("txt"), ["stop"])
        XCTAssertEqual(try toolbar("txt.stopped"), [])
        XCTAssertEqual(try json("txt.stopped")["status"] as? String, "Проверка CSV остановлена")
    }

    func testAPanicInACheck() throws {
        let csv = try file("a.csv", "a;b\n1;2\n")
        try launch([install(), open(csv), checked(0, "semicolon"), command("test-panic"), command("check"), has("status", "Проверить CSV не удалось"),
                    command("check"), window("Замечаний нет"), command("test-done")])
    }

    func testATabThatIsClosedDuringACheck() throws {
        let csv = try file("a.csv", String(repeating: "text;1;2;3\n", count: 200_000)), other = try file("b.csv", "a,b\n1\n2,3\n")
        try launch([install(), open(other), checked(1, "comma"), open(csv), command("test-slow", "200"), command("check"), pause(300),
                    ["op": "action", "name": "closeTab:"], command("test-slow", "0"), command("check"), window("предупреждений: 1"), command("test-done")])
    }

    // MARK: The table

    /// The button shows the whole file, whatever is selected, and the session remembers it.
    func testTheTableAfterARestart() throws {
        let text = "id;name\n1;Ann\n2;Bob\n", csv = try file("a.csv", text)
        try launch([
            install(), open(csv), checked(0, "semicolon"), ["op": "select", "range": [10, 3]],
            click("table"), table(2, 2, "table"), ui("shown"), sessionWritten,
        ])
        try launch([table(2, 2, "again"), ui("restarted"), click("table"), state("\"table\":null"), pause(100), ui("text")])
        for name in ["table", "again"] { XCTAssertEqual(try part(name)["part"] as? Bool, false, name) }
        XCTAssertEqual(try part("table")["titles"] as? [String], ["id", "name"])
        for name in ["shown", "restarted", "text"] {
            XCTAssertEqual(try cover(name), name == "text" ? "" : "table", name)
            XCTAssertEqual(try json(name)["text"] as? String, text, name)
            XCTAssertEqual(try json(name)["dirty"] as? Bool, false, name)
            XCTAssertEqual(try toolbar(name), items, name)
        }
        XCTAssertEqual(try json("shown")["status"] as? String, "Запись 2, столбец 2, name")
        XCTAssertEqual(try json("shown")["selection"] as? [Int], [10, 3], "the table only looks at the text")
    }

    func testACellIsChangedInTheText() throws {
        let csv = try file("a.csv", "id,name\n1,Ann\n2,Bob\n")
        try launch([
            install(), open(csv), checked(0, "comma"), command("table"), table(2, 2), press("shift+down"), press("cmd+down"), press("cmd+right"),
            command("table"), state("\"table\":null"), ui("text"), type("x"), command("table"), table(2, 2, "table"),
        ])
        XCTAssertEqual(try json("text")["selection"] as? [Int], [16, 0])
        XCTAssertEqual(try part("table")["block"] as? [Int], [1, 1, 1, 1])
        XCTAssertEqual((try json("table")["announced"] as? [String])?.last, "xBob. Запись 3, столбец 2, name")
    }

    /// The space bar shows the whole value.
    func testTheWholeValueWithItsFirstCharacter() throws {
        let text = "a,b\n1,\"\u{FEFF}x\n\"\n", csv = try file("a.csv", text)
        try launch([
            install(), open(csv), checked(0, "comma"), click("table"), table(1, 2), press("\u{F703}"), press(" "),
            state("x\\u000a\"]", "whole"), ui("shown"),
        ])
        XCTAssertEqual(try part("whole")["block"] as? [Int], [0, 1, 0, 1])
        XCTAssertEqual((try part("whole")["whole"] as? [String])?.count, 1)
        XCTAssertEqual(try cover("shown"), "table")
        XCTAssertEqual(try json("shown")["dirty"] as? Bool, false)
        XCTAssertEqual(try Data(contentsOf: csv), Data(text.utf8))
    }

    // MARK: A cell is changed in the table

    /// The delimiter and the quotes of the value are escaped, only this cell changes, and one ⌘Z takes it back.
    func testEditingWithTheDelimiter() throws {
        let cases: [(delimiter: String, name: String, end: String)] = [(",", "comma", "\n"), (";", "semicolon", "\r\n"), ("\t", "tab", "\n"), ("|", "pipe", "\r\n")]
        var steps = [install()]
        for (i, c) in cases.enumerated() {
            let csv = try file("\(i).csv", rows([["id", "name", "note"], ["1", "\"Ann\"", " x "], ["2", "Bob", ""]], c.delimiter, c.end))
            steps += [open(csv), checked(0, c.name), command("table"), table(2, 3), press("\u{F703}"), press("\u{F701}"), press("return"), opened("Bob"),
                      typeHere("\(c.delimiter)\"y\""), press("return"), table(2, 3, "\(i).table"), checked(0, c.name), ui("\(i).changed"),
                      system("cmd+z"), checked(0, c.name), table(2, 3), ui("\(i).undone"), command("table"), state("\"table\":null")]
        }
        try launch(steps)
        for (i, c) in cases.enumerated() {
            let text = { (bob: String) in self.rows([["id", "name", "note"], ["1", "\"Ann\"", " x "], ["2", bob, ""]], c.delimiter, c.end) }
            XCTAssertEqual(try json("\(i).changed")["text"] as? String, text("\"Bob\(c.delimiter)\"\"y\"\"\""), c.name)
            XCTAssertEqual(try json("\(i).undone")["text"] as? String, text("Bob"), c.name)
            XCTAssertEqual(try json("\(i).undone")["dirty"] as? Bool, false, c.name)
            XCTAssertEqual(try part("\(i).table")["open"] as? [String], [], c.name)
        }
    }

    /// ⇧↩ gives the break of the file. ⌘S while the cell is open saves what is typed in it. Esc changes nothing.
    func testEditingWithBreaksAndSaving() throws {
        for (name, end) in [("lf", "\n"), ("crlf", "\r\n")] {
            let csv = try file("\(name).csv", rows([["a", "b"], ["1", "2"], ["3", "4"]], ",", end))
            try launch([
                install(), open(csv), checked(0, "comma"), command("table"), table(2, 2), press("return"), opened("1"), typeHere("x"), press("shift+return"), typeHere("y"),
                system("cmd+s"), pause(200), ui("\(name).saved"), state("", "\(name).closed"),
                press("return"), typeHere("no"), press("\u{1b}"), pause(100), ui("\(name).escaped"),
            ])
            let want = rows([["a", "b"], ["\"1x\(end)y\"", "2"], ["3", "4"]], ",", end)
            XCTAssertEqual(try String(decoding: Data(contentsOf: csv), as: UTF8.self), want, name)
            for n in ["saved", "escaped"] {
                XCTAssertEqual(try json("\(name).\(n)")["text"] as? String, want, name)
                XCTAssertEqual(try json("\(name).\(n)")["dirty"] as? Bool, false, name)
            }
        }
    }

    /// The table of a part stays with new bounds, for the next edits and for ⌘Z.
    func testEditingInATableOfAPart() throws {
        let csv = try file("a.csv", "a;b\n1;2\n3;4\n5;6\n7;8\n")
        try launch([
            install(), open(csv), checked(0, "semicolon"), ["op": "select", "range": [4, 12]], command("table-part"), table(3, 2, ofPart: true),
            press("return"), opened("1"), typeHere(";long"), press("return"), table(3, 2, "first", ofPart: true), checked(0, "semicolon"),
            press("cmd+down"), press("cmd+right"), press("return"), opened("6"), typeHere("0"), press("return"), table(3, 2, "second", ofPart: true), checked(0, "semicolon"), ui("changed"),
            system("cmd+z"), checked(0, "semicolon"), table(3, 2, "undone", ofPart: true), ui("text"),
        ])
        XCTAssertEqual(try json("changed")["text"] as? String, "a;b\n\"1;long\";2\n3;4\n5;60\n7;8\n")
        XCTAssertEqual(try json("text")["text"] as? String, "a;b\n\"1;long\";2\n3;4\n5;6\n7;8\n")
        for name in ["first", "second", "undone"] { XCTAssertEqual(try part(name)["part"] as? Bool, true, name) }
    }

    /// Another tab and quitting while a cell is open: what is typed is in the text.
    func testLeavingAnOpenCell() throws {
        let a = try file("a.csv", "a,b\n1,2\n"), b = try file("b.txt", "text"), c = try file("c.csv", "a,b\n1,2\n")
        let start = [checked(0, "comma"), command("table"), table(1, 2), press("return"), opened("1"), typeHere("typed")]
        try launch([install(), open(a)] + start + [open(b), pause(200), open(a), pause(200), ui("a")] + [open(c)] + start)
        XCTAssertEqual(try json("a")["text"] as? String, "a,b\n1typed,2\n")
        try launch([open(c), pause(200), ui("c")])
        XCTAssertEqual(try json("c")["text"] as? String, "a,b\n1typed,2\n", "after a restart")
    }

    /// ⌘W while a cell is open: the question is about the text with what is typed.
    func testClosingTheTabWithAnOpenCell() throws {
        let csv = try file("a.csv", "a,b\n1,2\n")
        try launch([
            install(), open(csv), checked(0, "comma"), command("table"), table(1, 2), press("return"), opened("1"), typeHere(",x"),
            press("cmd+w"), pause(300), ["op": "answer", "name": "first"], pause(500),
        ])
        XCTAssertEqual(try String(decoding: Data(contentsOf: csv), as: UTF8.self), "a,b\n\"1,x\",2\n")
    }

    /// No key is lost while a large table is read again after an edit.
    func testFastTypingInALargeTable() throws {
        let csv = try file("a.csv", "a,b\n" + (0..<60_000).map { "\($0),some text\n" }.joined())
        try launch([
            install(), open(csv), checked(0, "comma"), command("table"), table(60_000, 2), press("return"), opened("0"), typeHere("x"), press("return"), press("return"),
            press("y"), press("return"), press("return"), press("z"), press("tab"),
            state("\"open\":[]"), checked(0, "comma"), table(60_000, 2, "table"), ui("text"),
        ])
        XCTAssertTrue(try XCTUnwrap(json("text")["text"] as? String).hasPrefix("a,b\n0x,some text\n1y,some text\n2z,some text\n3,"))
        XCTAssertEqual(try part("table")["block"] as? [Int], [2, 1, 2, 1])
    }

    private func rows(_ rows: [[String]], _ delimiter: String, _ end: String) -> String { rows.map { $0.joined(separator: delimiter) + end }.joined() }
    /// A cell is open with this value.
    private func opened(_ value: String) -> [String: Any] { state("\"open\":[\"\(value)\"]") }
    /// Into the open cell.
    private func typeHere(_ text: String) -> [String: Any] { ["op": "type", "text": text, "flags": ["focus"]] }
    private func system(_ key: String) -> [String: Any] { ["op": "system-key", "name": key] }

    func testTheCellOfTheCursor() throws {
        let line = "1,2,3\n", csv = try file("a.csv", String(repeating: line, count: 20_000))
        try launch([install(), open(csv), checked(0, "comma"), ["op": "select", "range": [line.utf8.count * 15_000 + 2, 0]], command("table"), table(19_999, 3), pause(200),
                    state("", "table")])
        XCTAssertEqual(try part("table")["block"] as? [Int], [14_999, 1, 14_999, 1])
        let seen = try XCTUnwrap(part("table")["seenRows"] as? [Int])
        XCTAssertTrue((seen[0]..<seen[0] + seen[1]).contains(14_999), "\(seen)")
    }

    func testTheRecordsBeforeAnError() throws {
        let text = "a,b\n1,2\n3,4\n5,6\n7,\"8\n9,10\n", csv = try file("a.csv", text)
        try launch([
            install(), open(csv), checked(1, "comma"), command("table"), table(3, 2, "table"),
            command("next"), state("\"table\":null"), pause(100), ui("text"),
        ])
        XCTAssertEqual(try part("table")["message"] as? [String], ["Показаны записи до ошибки. Ошибка: кавычка не закрыта (строка 5, запись 5, столбец 2)"])
        XCTAssertEqual(try json("text")["selection"] as? [Int], [18, 0])
        XCTAssertEqual(try json("text")["dirty"] as? Bool, false)
    }

    func testAnotherDelimiterInTheTable() throws {
        let text = "a,b;c\n1,2;3\n4,5;6,7\n", csv = try file("a.csv", text)
        try launch([
            install(), open(csv), command("delimiter-1"), checked(1, "comma"), command("table"), table(2, 3, "before"), press("cmd+down"),
            ["op": "toolbarClick", "name": "delimiter", "index": 2], table(2, 2, "after"), ui("ui"), command("header"), table(3, 2, "header"),
        ])
        XCTAssertEqual(try ["before", "after", "header"].map { try part($0)["titles"] as? [String] }, [["a", "b;c", "3"], ["a,b", "c"], ["1", "2"]])
        XCTAssertEqual(try part("after")["block"] as? [Int], [1, 0, 1, 0], "the same place of the text")
        XCTAssertEqual(try json("ui")["text"] as? String, text)
        XCTAssertEqual(try json("ui")["dirty"] as? Bool, false)
    }

    /// The table of a part goes away with an edit, and nothing of it is left in the session.
    func testUndoUnderATableOfAPart() throws {
        let csv = try file("a.csv", "a;b\n1;2\n3;4\n5;6\n7;8\n")
        try launch([
            install(), open(csv), checked(0, "semicolon"), ["op": "select", "range": [3, 0]], type("x"), checked(0, "semicolon"),
            ["op": "select", "range": [5, 12]], command("table-part"), table(3, 2, "part", ofPart: true), ui("shown"),
            ["op": "system-key", "name": "cmd+z"], state("\"table\":null"), pause(100), ui("undone"),
            ["op": "select", "range": [4, 12]], command("table-part"), table(3, 2, ofPart: true), sessionWritten,
        ])
        try launch([open(csv), checked(0, "semicolon"), state("", "restarted"), ui("text")])
        XCTAssertEqual(try part("part")["titles"] as? [String], ["1", "2"])
        XCTAssertEqual(try part("part")["part"] as? Bool, true)
        XCTAssertEqual(try cover("shown"), "part")
        XCTAssertEqual(try json("undone")["text"] as? String, "a;b\n1;2\n3;4\n5;6\n7;8\n")
        XCTAssertEqual(try cover("undone"), "")
        XCTAssertTrue(try json("restarted")["table"] is NSNull)
        XCTAssertEqual(try cover("text"), "")
    }

    func testUndoSearchAndCheckUnderTheTable() throws {
        let text = "a;b\n1;2\n3\n", csv = try file("a.csv", text)
        try launch([
            install(), open(csv), checked(1, "semicolon"), ["op": "select", "range": [9, 0]], type(";4;5"), checked(1, "semicolon"),
            command("table"), table(2, 3, "table"), ["op": "system-key", "name": "cmd+z"], table(2, 2, "undone"), ui("undone.ui"),
            press("cmd+f"), state("\"table\":null"), pause(100), ui("find"),
            command("table"), table(2, 2), command("check"), window("предупреждений: 1"), command("test-done"), pause(100), ui("checked"), state("", "closed"),
        ])
        XCTAssertEqual(try part("table")["block"] as? [Int], [1, 2, 1, 2])
        XCTAssertEqual(try json("undone.ui")["text"] as? String, text)
        XCTAssertEqual(try cover("undone.ui"), "table")
        for name in ["find", "checked"] { XCTAssertEqual(try cover(name), "", name) }
        XCTAssertTrue(try json("closed")["table"] is NSNull)
        XCTAssertEqual(try json("checked")["selection"] as? [Int], [8, 0])
    }

    /// The check reads the text for the table once more: the cell stays, and the cursor goes to it.
    func testACheckKeepsTheCell() throws {
        let csv = try file("a.csv", (1...50).map { "\($0),x\n" }.joined())
        try launch([
            install(), open(csv), checked(0, "comma"), command("table"), table(49, 2), press("cmd+down"), press("cmd+right"),
            command("check"), window("Замечаний нет"), command("test-done"), pause(100), state("", "checked"),
            ["op": "pluginSettings", "name": id, "text": "{\"check_typing\": false}"], pause(300),
            ["op": "pluginSettings", "name": id, "text": "{\"check_typing\": true}"], pause(300), state("", "switched"),
            command("table"), state("\"table\":null"), pause(100), ui("text"),
        ])
        for name in ["checked", "switched"] { XCTAssertEqual(try part(name)["block"] as? [Int], [48, 1, 48, 1], name) }
        XCTAssertEqual((try json("switched")["announced"] as? [String])?.filter { $0.contains("Запись 2") }.count, 1, "only when the table was opened")
        XCTAssertEqual(try json("text")["selection"] as? [Int], [239, 0], "the last x")
    }

    func testTurningOffUnderTheTable() throws {
        let text = "a;b\n1;2\n", csv = try file("a.csv", text), newer = try update()
        try launch([
            install(), open(csv), checked(0, "semicolon"), command("table"), table(1, 2), ["op": "disablePlugin", "name": id], pause(200), ui("off"),
            ["op": "enablePlugin", "name": id], checked(0, "semicolon"), state("", "on"), command("table"), pause(200), state("", "switched"),
            command("delimiter-0"), ["op": "installPlugin", "path": newer.path], has("toolbar", "delimiter"), checked(0, "semicolon"), command("wider"), ui("updated"),
        ])
        XCTAssertEqual(try cover("off"), "")
        XCTAssertEqual(try json("off")["text"] as? String, text)
        XCTAssertEqual(try json("off")["dirty"] as? Bool, false)
        XCTAssertEqual(try toolbar("off"), [])
        XCTAssertEqual(try toolbar("updated"), items)
    }

    /// The buttons come with the table, and what is chosen there is only for this part.
    func testATableInAnotherFile() throws {
        let before = "Письмо\n\n", csv = "a,b;c\n1,2;3\n", txt = try file("a.txt", before + csv + "Конец\n")
        try launch([
            install(), open(txt), pause(300), ["op": "select", "range": [before.utf16.count, csv.utf16.count]],
            command("table"), table(1, 2, "part", ofPart: true), ui("shown"), ["op": "toolbarClick", "name": "delimiter", "index": 1],
            // Not by the size: the table by the other delimiter is as large.
            state(#""titles":["a","b;c"]"#, "comma"),
            click("header"), table(2, 2, "header", ofPart: true), command("table"), state("\"table\":null"), pause(100), ui("text"),
            ["op": "select", "range": [0, 0]], command("table"), table(5, 2, "whole"), ui("whole.ui"), command("table"),
        ])
        XCTAssertEqual(try part("part")["part"] as? Bool, true)
        XCTAssertEqual(try part("whole")["part"] as? Bool, false)
        XCTAssertEqual(try ["part", "comma", "header"].map { try part($0)["titles"] as? [String] }, [["a,b", "c"], ["a", "b;c"], ["1", "2"]])
        XCTAssertEqual(try toolbar("shown"), items)
        XCTAssertEqual(try toolbar("whole.ui"), items)
        XCTAssertEqual(try toolbar("text"), [])
        XCTAssertEqual(try json("text")["status"] as? String, "")
        XCTAssertEqual(try json("text")["dirty"] as? Bool, false)
    }

    func testALongReadingAndATableThatIsTooWide() throws {
        let long = try file("a.csv", String(repeating: "text;1;2;3\n", count: 200_000)), wide = try file("b.csv", String(repeating: ",", count: 5000) + "\n")
        try launch([
            install(), open(long), checked(0, "semicolon"), command("test-slow", "400"), command("table"), has("status", "Чтение CSV: "), ui("reading"),
            click("stop"), state("\"table\":null"), pause(100), ui("stopped"), command("test-slow", "0"), command("table"), table(199_999, 4),
            open(wide), checked(1000, "comma"), command("table"), has("status", "Таблица не показана: в ней больше 5000 столбцов"), ui("wide"),
            command("wider"), has("status", "Сначала откройте таблицу"), command("table-part"), has("status", "Сначала выделите текст"),
        ])
        XCTAssertEqual(try toolbar("reading").first, "stop")
        XCTAssertTrue(try XCTUnwrap(json("stopped")["status"] as? String).hasPrefix("Таблица закрыта, чтение остановлено"))
        for name in ["stopped", "wide"] {
            XCTAssertEqual(try cover(name), "", name)
            XCTAssertEqual(try toolbar(name), items, name)
        }
    }

    // MARK: The plugin

    func testInstallTurnOffAndUpdateWithoutARestart() throws {
        let text = "a,b\n1\n2,3\n", csv = try file("a.csv", text), newer = try update()
        try launch([
            open(csv), pause(200), ui("without"), install(), checked(1, "comma"), ui("with"),
            command("delimiter-2"), checked(0, "semicolon"), command("header"), command("delimiter-0"), checked(1, "comma"),
            ["op": "disablePlugin", "name": id], pause(100), ui("off"), ["op": "enablePlugin", "name": id], checked(1, "comma"), ui("on"),
            ["op": "pluginSettings", "name": id, "text": "{\"check_typing\": false}"], pause(100),
            ["op": "installPlugin", "path": newer.path], has("toolbar", "delimiter"), command("test-state", path("updated.state")),
            pause(700), ui("updated"), command("check"), window("предупреждений: 1"), command("test-done"),
        ])
        for name in ["without", "off"] {
            XCTAssertEqual(try toolbar(name), [], name)
            XCTAssertEqual(try json(name)["status"] as? String, "", name)
            XCTAssertFalse(try menu(name).contains("Проверить CSV"), name)
            XCTAssertEqual(try json(name)["text"] as? String, text, name)
            XCTAssertEqual(try json(name)["dirty"] as? Bool, false, name)
        }
        for name in ["with", "on", "updated"] {
            XCTAssertEqual(try toolbar(name).count, items.count, name)
            XCTAssertTrue(try menu(name).contains("Проверить CSV"), name)
        }
        XCTAssertEqual(try json("updated")["status"] as? String, "Столбец 1", "the settings and the choice are kept")
    }

    /// No Russian text with another language of the interface, and none of these languages looks like another.
    func testEveryLanguage() throws {
        let csv = try file("a.csv", "a,b\n1\n2,3\n")
        var seen = Set<String>()
        // Spanish and Portuguese are plugins of the interface that come with the app.
        let shipped = root.appendingPathComponent("shipped"), plugins = packageRoot.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: shipped, withIntermediateDirectories: true)
        for name in ["lang-es", "lang-pt-br", "lang-pt-pt"] {
            try FileManager.default.copyItem(at: plugins.appendingPathComponent(name), to: shipped.appendingPathComponent(name))
        }
        for language in ["en", "es", "pt-BR", "pt-PT"] {
            try launch([install(), open(csv), checked(1, "comma"), ui(language), command("check"), window("\"window\":[\"", "\(language).window"), command("test-done"),
                        pause(100), command("convert"), window("\"window\":[\"", "\(language).ask"), command("test-done"), checked(1, "semicolon"), ui("\(language).changed"),
                        command("table"), table(2, 2, "\(language).table"), ui("\(language).shown")],
                       env: ["ZNOTES_LANG": language, "ZNOTES_SUPPORT_DIR": path("support-" + language), "ZNOTES_BUILTIN_PLUGINS_DIR": shipped.path])
            let bar = try XCTUnwrap(json(language)["toolbar"] as? [[String: Any]])
            // Part by part: Swift 6.1 does not type-check the sum of these arrays in reasonable time.
            var texts: [String] = bar.flatMap { item -> [String] in [item["title"] as? String ?? "", item["label"] as? String ?? ""] }
            for name in [language, "\(language).changed", "\(language).shown"] { texts.append(try json(name)["status"] as? String ?? "") }
            texts += try window("\(language).window")
            texts += try window("\(language).ask")
            texts += try json("\(language).table")["announced"] as? [String] ?? []
            let all = texts.joined(separator: "\n")
            XCTAssertNil(all.range(of: "[А-Яа-я]", options: .regularExpression), "\(language): \(all)")
            XCTAssertTrue(seen.insert(all).inserted, language)
        }
    }

    // MARK: Helpers

    /// The same plugin with a newer version.
    private func update() throws -> URL {
        let newer = root.appendingPathComponent("newer")
        try FileManager.default.copyItem(at: try dist(), to: newer)
        let manifest = newer.appendingPathComponent("plugin.json")
        let old = try String(contentsOf: manifest, encoding: .utf8)
        let changed = old.replacingOccurrences(of: #""version": "\d+\.\d+\.\d+""#, with: #""version": "99.0.0""#, options: .regularExpression)
        XCTAssertNotEqual(old, changed)
        try changed.write(to: manifest, atomically: true, encoding: .utf8)
        return newer
    }

    private func install() -> [String: Any] { ["op": "installPlugin", "path": (try? dist().path) ?? ""] }
    private func open(_ url: URL) -> [String: Any] { ["op": "open", "path": url.path] }
    private func pause(_ ms: Int) -> [String: Any] { ["op": "wait", "ms": ms] }
    private func type(_ text: String) -> [String: Any] { ["op": "type", "text": text] }
    private var sessionWritten: [String: Any] { ["op": "session-wait"] }
    private func ui(_ name: String) -> [String: Any] { ["op": "pluginState", "path": path(name)] }
    private func has(_ key: String, _ text: String) -> [String: Any] { ["op": "ui-wait", "name": key, "text": text] }

    private func command(_ name: String, _ argument: String? = nil) -> [String: Any] {
        var step: [String: Any] = ["op": "pluginCommand", "name": "\(id)/\(name)"]
        step["text"] = argument
        return step
    }

    /// A command of the tests with an argument: `id:argument`.
    private func command(_ name: String, _: String?, _ argument: String) -> [String: Any] {
        ["op": "pluginCommand", "name": "\(id)/\(name):\(argument)"]
    }

    /// The check of the last edit is over and has found so much.
    private func checked(_ issues: Int, _ delimiter: String) -> [String: Any] {
        state("\"busy\":false,\"issues\":\(issues),\"delimiter\":\"\(delimiter)\"")
    }

    /// The window with the result has the text.
    private func window(_ text: String, _ name: String = "window-\(UUID().uuidString)") -> [String: Any] {
        state(text, name)
    }

    private func state(_ want: String, _ name: String = "until-\(UUID().uuidString)") -> [String: Any] {
        ["op": "pluginUntil", "name": "\(id)/test-state", "path": path(name), "pattern": want, "timeout": 20]
    }

    /// The part on the screen has so many pieces of text in colors of columns.
    private func colored(_ pieces: Int) -> [String: Any] { state("\"colored\":\(pieces),") }

    private func click(_ item: String) -> [String: Any] { ["op": "toolbarClick", "name": item] }
    private func press(_ key: String) -> [String: Any] { ["op": "press", "name": key] }

    /// The table has the text as it is now, with so many records and columns. The size alone is not enough: the table that
    /// is not read again yet may be as large. `ofPart`: it shows a selection.
    private func table(_ rows: Int, _ columns: Int, _ name: String = "until-\(UUID().uuidString)", ofPart: Bool = false) -> [String: Any] {
        state("\"ready\":true,\"part\":\(ofPart),\"rows\":\(rows),\"columns\":\(columns),", name)
    }
    private func part(_ name: String) throws -> [String: Any] { try XCTUnwrap(json(name)["table"] as? [String: Any], name) }

    /// The panel in place of the text; empty: there is none.
    private func cover(_ name: String) throws -> String { (try json(name)["cover"] as? [String: Any])?["id"] as? String ?? "" }

    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func json(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(name))) as? [String: Any], name)
    }

    /// Texts of the window with the result.
    private func window(_ name: String) throws -> [String] { try XCTUnwrap(json(name)["window"] as? [String], name) }
    private func bar(_ name: String) throws -> [[String: Any]] { try XCTUnwrap(json(name)["toolbar"] as? [[String: Any]], name) }
    private func toolbar(_ name: String) throws -> [String] {
        try bar(name).filter { $0["plugin"] as? String == id }.compactMap { $0["id"] as? String }.filter { $0 != "line" }
    }
    private func selected(_ item: String, _ name: String) throws -> Int? { try bar(name).first { $0["id"] as? String == item }?["selected"] as? Int }
    private func menu(_ name: String) throws -> [String] {
        func titles(_ items: [[String: Any]]) -> [String] {
            items.flatMap { [$0["title"] as? String ?? ""] + titles($0["items"] as? [[String: Any]] ?? []) }
        }
        return titles(try XCTUnwrap(json(name)["menu"] as? [[String: Any]], name))
    }

    private func launch(_ steps: [[String: Any]], env extra: [String: String] = [:], file: StaticString = #filePath, line: UInt = #line) throws {
        let script = root.appendingPathComponent("script-\(UUID().uuidString).json"), log = root.appendingPathComponent("log")
        try JSONSerialization.data(withJSONObject: steps + [["op": "quit"]]).write(to: script)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        _ = try dist()
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = path("support")
        env["ZNOTES_LANG"] = "ru"
        env["ZNOTES_TEST_SCRIPT"] = script.path
        p.environment = env.merging(extra) { $1 }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = try FileHandle(forWritingTo: log)
        try p.run()
        let deadline = Date().addingTimeInterval(90)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { reportStuck(p); killAndWait(p); XCTFail("app did not quit", file: file, line: line) }
        let why = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").suffix(4).joined(separator: "\n") ?? ""
        XCTAssertEqual(p.terminationStatus, 0, why, file: file, line: line)
    }

    private func dist() throws -> URL {
        let dist = packageRoot.appendingPathComponent("plugins/csv/dist/\(id)")
        if FileManager.default.fileExists(atPath: dist.appendingPathComponent("plugin.json").path) { return dist }
        if ProcessInfo.processInfo.environment["ZNOTES_RUST_REQUIRED"] == "1" { XCTFail("the CSV plugin is not built") }
        throw XCTSkip("the CSV plugin is not built (plugins/csv/build.sh)")
    }

    private func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }
}
