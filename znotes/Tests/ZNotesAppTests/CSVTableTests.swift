import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The table of the CSV plugin (plugins/csv/build.sh) in a real window: cells, keys, the mouse, the clipboard, VoiceOver.
final class CSVTableTests: XCTestCase {
    private static var keepAlive: [Any] = []
    private let id = "dev.znotes.csv"
    private var support: URL!
    private var app: AppController!
    private var wc: MainWindowController!
    private var runtime: PluginRuntime { app.plugins!.runtime }
    private var doc: Document { wc.activeDocument! }
    private var window: NSWindow { wc.window! }

    override func setUpWithError() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dist = package.appendingPathComponent("plugins/csv/dist/\(id)")
        guard FileManager.default.fileExists(atPath: dist.appendingPathComponent("plugin.json").path) else {
            if ProcessInfo.processInfo.environment["ZNOTES_RUST_REQUIRED"] == "1" { XCTFail("the CSV plugin is not built") }
            throw XCTSkip("the CSV plugin is not built (plugins/csv/build.sh)")
        }
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-csv-table-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        // The commands `test-…` of the plugin. The app reads its environment once: before this, so it gets no test mode of its own.
        XCTAssertFalse(TestHooks.isActive)
        setenv("ZNOTES_TEST_SCRIPT", "none", 1)
        AppSettings().save()
        app = AppController()
        Self.keepAlive.append(app!)
        app.applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        try runtime.store.install(try runtime.store.inspect(dist), stripQuarantine: true)
        try runtime.enable(id)
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 900, height: 500))
        Self.keepAlive.append(wc!)
        wc.showWindow(nil)
    }

    override func tearDownWithError() throws {
        for name in ["ZNOTES_SUPPORT_DIR", "ZNOTES_TEST_SCRIPT"] { unsetenv(name) }
        guard let app else { return }
        runtime.disable(id)
        for w in app.windowControllers {
            w.window?.makeFirstResponder(nil)
            w.window?.close()
        }
        PluginHost.shared = nil
        Document.onPluginTextChange = nil
        Document.diskLoader = nil
        Document.onPathChange = nil
        try? FileManager.default.removeItem(at: support)
    }

    /// The color of a character in the text.
    private func textColor(_ location: Int) -> NSColor? {
        let e = doc.editor!, start = e.lineIndex.start(ofLine: e.lineIndex.line(at: location))
        guard let tlm = e.textView.textLayoutManager, let at = tlm.location(tlm.documentRange.location, offsetBy: start),
              let p = tlm.textLayoutFragment(for: at)?.textElement as? NSTextParagraph else { return nil }
        return p.attributedString.attribute(.foregroundColor, at: location - start, effectiveRange: nil) as? NSColor
    }

    /// The text has been read and is in the table.
    private func waitForReading(_ delimiter: String) throws {
        try wait("read again") {
            let s = try state()
            return s["delimiter"] as? String == delimiter && s["busy"] as? Bool == false && (s["table"] as? [String: Any])?["ready"] as? Bool == true
        }
    }

    // MARK: Colors of the columns in the text

    func testAnotherDelimiterUnderTheTableGivesOtherColors() throws {
        try open("a,b;c,d\n1,2;3,4\n", table: false)
        run("delimiter-1")
        wait("the colors of the comma") { textColor(2) == .linkColor }
        try showTable()
        run("delimiter-2")
        try waitForReading("semicolon")
        run("table")
        waitForText()
        wait("the colors of the semicolon") { textColor(4) == .linkColor && textColor(2) == textColor(0) }
        XCTAssertNotEqual(textColor(0), .linkColor)
    }

    func testUndoUnderTheTableGivesOtherColors() throws {
        try open("a,b,c\n1,2,3\n", table: false)
        wait("colors") { textColor(2) == .linkColor }
        let tv = doc.editor!.textView
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tv.insertText("\"x,y\",", replacementRange: NSRange(location: NSNotFound, length: 0))
        wait("colors after typing") { textColor(6) == .linkColor }
        try showTable()
        doc.undoManager.undo()
        try waitForReading("comma")
        run("table")
        waitForText()
        wait("the colors as before") { textColor(2) == .linkColor && textColor(4) == .secondaryLabelColor }
        XCTAssertNotEqual(textColor(0), .linkColor)
    }

    /// Nothing of them is left when they are turned off while the table is shown.
    func testColorsAreTurnedOffUnderTheTable() throws {
        try open("a,b\n1,2\n", table: false)
        wait("colors") { textColor(2) == .linkColor }
        try showTable()
        run("delimiter-1")
        try waitForReading("comma")
        run("colors")
        run("table")
        waitForText()
        wait("no colors") { textColor(2) == textColor(0) }
    }

    // MARK: Cells

    /// The values are those of the file, whatever they look like, and the file is not touched.
    func testValuesOfAFileInAnotherEncoding() throws {
        let text = "Имя;Код;Длинное;Дата\r\nИванов;007;12345678901234567890;01.02\r\n\"a\"\"b\"; x ;\"1;2\";\r\n"
        let url = support.appendingPathComponent("a.csv"), bytes = try XCTUnwrap(text.data(using: .windowsCP1251))
        try bytes.write(to: url)
        app.open([url], in: wc)
        try showTable()
        XCTAssertEqual(table.tableColumns.map(\.title), ["Имя", "Код", "Длинное", "Дата"])
        XCTAssertEqual((0..<4).map { shown(0, $0) }, ["Иванов", "007", "12345678901234567890", "01.02"])
        XCTAssertEqual((0..<4).map { shown(1, $0) }, ["a\"b", " x ", "1;2", ""])
        XCTAssertFalse(doc.isDirty)
        XCTAssertFalse(doc.undoManager.canUndo)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testAnEmptyCellIsNotAMissingOne() throws {
        try open("a,b,c\n1,,\"two\nlines\"\n2\nx\u{0}y,\t,3\n")
        XCTAssertEqual(shown(0, 1), "")
        XCTAssertEqual(shown(1, 1), "")
        let empty = try cell(0, 1), missing = try cell(1, 1)
        XCTAssertFalse(empty.drawsBackground)
        XCTAssertTrue(missing.drawsBackground)
        XCTAssertEqual(shown(0, 2), "two⏎lines")
        XCTAssertEqual(shown(2, 0), "x␀y")
        XCTAssertEqual(shown(2, 1), "⇥")
        // The whole value by the space bar.
        try choose(0, 2)
        press(" ")
        XCTAssertEqual(try info("whole") as? [String], ["two\nlines"])
        press(" ")
        XCTAssertEqual(try info("whole") as? [String], [])
        press(" ")
        press(NSDownArrowFunctionKey)
        XCTAssertEqual(try info("whole") as? [String], [], "another cell")
    }

    /// VoiceOver hears where it is, and that an empty cell is not a missing one.
    func testVoiceOver() throws {
        try open("id,name\n1,Ann\n2,\n3\n")
        try choose(0, 1)
        press(NSDownArrowFunctionKey)
        press(NSDownArrowFunctionKey)
        XCTAssertEqual(Array(try announced().suffix(3)), [
            "Ann. " + L("Запись 2, столбец 2, name", "Record 2, column 2, name"),
            L("пустая ячейка. Запись 3, столбец 2, name", "empty cell. Record 3, column 2, name"),
            L("ячейки нет, запись короче. Запись 4, столбец 2, name", "no cell, the record is shorter. Record 4, column 2, name"),
        ])
        // The cells themselves, for the cursor of VoiceOver.
        XCTAssertEqual(heard(0, 1), ["Ann", ""])
        XCTAssertEqual(heard(1, 1), ["", L("пустая ячейка", "empty cell")])
        XCTAssertEqual(heard(2, 1), ["", L("ячейки нет, запись короче", "no cell, the record is shorter")])
        XCTAssertEqual(heard(2, 0), ["3", ""])
    }

    // MARK: Keys and the mouse

    func testKeys() throws {
        try open("a,b,c\n" + (1...100).map { "\($0),x\($0),y\n" }.joined())
        try choose(0, 0)
        for (key, flags, want) in [
            (NSDownArrowFunctionKey, [], [1, 0]), (NSRightArrowFunctionKey, [], [1, 1]), (NSUpArrowFunctionKey, [], [0, 1]), (NSUpArrowFunctionKey, [], [0, 1]),
            (NSLeftArrowFunctionKey, [], [0, 0]), (NSDownArrowFunctionKey, .command, [99, 0]), (NSRightArrowFunctionKey, .command, [99, 2]),
            (NSHomeFunctionKey, [], [0, 2]), (NSEndFunctionKey, [], [99, 2]),
        ] as [(Int, NSEvent.ModifierFlags, [Int])] {
            press(key, flags)
            XCTAssertEqual(try block(), want + want)
        }
        XCTAssertTrue(table.rows(in: table.visibleRect).contains(99))
        press(NSPageUpFunctionKey)
        XCTAssertLessThan(try block()[2], 90)
        // Typing does nothing.
        let text = doc.text
        for key in ["x", "\u{7f}", "\t"] { press(key) }
        XCTAssertEqual(doc.text, text)
        XCTAssertFalse(doc.isDirty)
    }

    func testCommandReturnGoesToTheText() throws {
        try open("a,b\n1,\"q\"\n3,4\n")
        try choose(0, 1)
        commandReturn()
        waitForText()
        XCTAssertEqual(doc.editor!.textView.selectedRange(), NSRange(location: 7, length: 0), "in the quotes")
        XCTAssertTrue(window.firstResponder === doc.editor!.textView)
        try showTable()
        XCTAssertEqual(try block(), [0, 1, 0, 1])
        click(1, 0, count: 1)
        XCTAssertEqual(try block(), [1, 0, 1, 0])
        commandReturn()
        waitForText()
        XCTAssertEqual(doc.editor!.textView.selectedRange(), NSRange(location: 10, length: 0))
    }

    /// Nobody has gone to another cell: the selection in the text stays.
    func testTheTableOnlyLooksAtTheText() throws {
        try open("name,b\nfirst,2\n", table: false)
        doc.editor!.textView.setSelectedRange(NSRange(location: 7, length: 5))
        try showTable()
        XCTAssertEqual(try block(), [0, 0, 0, 0])
        run("table")
        waitForText()
        XCTAssertEqual(doc.editor!.textView.selectedRange(), NSRange(location: 7, length: 5))
    }

    func testCopy() throws {
        try open("a,b,c\n1,\"x\ty\",3\n4,\"5\n6\",7\n")
        try choose(0, 0)
        press(NSRightArrowFunctionKey, .shift)
        press(NSDownArrowFunctionKey, .shift)
        XCTAssertEqual(try block(), [0, 0, 1, 1])
        let board = NSPasteboard.general, before = board.string(forType: .string)
        defer {
            board.clearContents()
            if let before { board.setString(before, forType: .string) }
        }
        XCTAssertTrue(NSApp.sendAction(#selector(NSText.copy(_:)), to: table, from: nil))
        XCTAssertEqual(board.string(forType: .string), "1\t\"x\ty\"\n4\t\"5\n6\"")
        XCTAssertTrue(NSApp.sendAction(#selector(NSText.selectAll(_:)), to: table, from: nil))
        settle()
        XCTAssertTrue(NSApp.sendAction(#selector(NSText.copy(_:)), to: table, from: nil))
        XCTAssertEqual(board.string(forType: .string), "1\t\"x\ty\"\t3\n4\t\"5\n6\"\t7")
    }

    func testWidths() throws {
        try open("a,b\n1,\(String(repeating: "long ", count: 100))\n\(String(repeating: "w", count: 12)),2\n")
        let columns = table.tableColumns
        XCTAssertGreaterThan(columns[0].width, 80, "by the content")
        XCTAssertEqual(columns[1].width, 320, "no wider than this by itself")
        let header = try XCTUnwrap(table.headerView), before = columns[0].width
        // The edge of the first title is dragged.
        let edge = NSPoint(x: header.headerRect(ofColumn: 0).maxX - 1, y: header.bounds.midY)
        drag(in: header, from: edge, to: NSPoint(x: edge.x + 60, y: edge.y))
        XCTAssertEqual(columns[0].width, before + 60, accuracy: 8)
        try choose(0, 1)
        run("narrower")
        XCTAssertEqual(columns[1].width, 296)
        press(NSLeftArrowFunctionKey, .option)
        XCTAssertEqual(columns[1].width, 272)
        press(NSRightArrowFunctionKey, .option)
        run("wider")
        run("wider")
        XCTAssertEqual(columns[1].width, 344)
        XCTAssertFalse(doc.isDirty)
        let widths = columns.map(\.width)
        run("table")
        waitForText()
        try showTable()
        XCTAssertEqual(table.tableColumns.map(\.width), widths, "the tab remembers them")
    }

    /// The names and the numbers do not scroll away.
    func testHeaderAndNumbersStay() throws {
        let row = (0..<200).map { "v\($0)" }.joined(separator: ",") + "\n"
        try open(String(repeating: row, count: 300))
        let scroll = try XCTUnwrap(table.enclosingScrollView), ruler = try XCTUnwrap(scroll.verticalRulerView)
        table.scrollRowToVisible(298)
        table.scrollColumnToVisible(199)
        settle()
        let header = try XCTUnwrap(table.headerView)
        XCTAssertGreaterThan(header.visibleRect.height, 15)
        XCTAssertTrue(ruler.frame.minX == 0 && ruler.frame.width > 20 && !ruler.isHidden)
        XCTAssertEqual(header.convert(header.headerRect(ofColumn: 199), to: nil).minX, table.convert(table.rect(ofColumn: 199), to: nil).minX,
                       accuracy: 1, "the title is above its column")
        XCTAssertTrue(table.columnIndexes(in: table.visibleRect).contains(199))
        // Next to the titles there is no number: the record under them is not seen.
        let titles = ruler.convert(header.bounds, from: header)
        let image = try XCTUnwrap(ruler.bitmapImageRepForCachingDisplay(in: titles.intersection(ruler.bounds)))
        ruler.cacheDisplay(in: titles.intersection(ruler.bounds), to: image)
        let colors = Set((0..<image.pixelsHigh).flatMap { y in (0..<image.pixelsWide - 4).compactMap { image.colorAt(x: $0, y: y) } })
        XCTAssertEqual(colors.count, 1, "\(colors.count) colors")
    }

    // MARK: Large tables

    func testAThousandColumnsAndTooMany() throws {
        try open(String(repeating: (0..<1000).map(String.init).joined(separator: ",") + "\n", count: 5))
        wait("all the columns") { table.numberOfColumns == 1000 }
        XCTAssertEqual(shown(3, 999), "999")
        // Other titles for all of them: the same cell stays on the screen.
        table.scrollColumnToVisible(700)
        click(2, 700, count: 1)
        run("header")
        wait("the titles") { table.numberOfColumns == 1000 && table.tableColumns[999].title == "1000" && table.numberOfRows == 5 }
        XCTAssertEqual(try block(), [3, 700, 3, 700])
        XCTAssertTrue(table.columnIndexes(in: table.visibleRect).contains(700))
        XCTAssertEqual(shown(3, 999), "999")
        let wide = String(repeating: ",", count: 5000) + "\n"
        wc.addDocument(app.makeUntitledDocument(text: wide + wide))
        settle()
        run("table")
        waitForText()
        let want = L("Таблица не показана: в ней больше 5000 столбцов", "The table is not shown: it has more than 5000 columns")
        wait("the reason") { wc.statusBar.pluginStatus.stringValue.contains(want) }
    }

    /// The strip above the table takes to the error.
    func testTheErrorTheTableEndsBefore() throws {
        try open("a,b\n1,2\n3,4\n5,6\n7,\"8\n9,10\n")
        XCTAssertEqual(table.numberOfRows, 3)
        XCTAssertEqual(shown(2, 1), "6")
        let button = try XCTUnwrap(find(in: wc.cover!) { (b: NSButton) in b.title == L("Перейти к ошибке", "Go to Error") })
        XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)
        button.performClick(nil)
        waitForText()
        XCTAssertEqual(doc.editor!.textView.selectedRange(), NSRange(location: 18, length: 0))
        XCTAssertFalse(doc.isDirty)
    }

    func testBothThemes() throws {
        try open("a,b\n1,\n2\n")
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: name)
            settle()
            let (text, empty, missing) = (try color(0, 0), try color(0, 1), try color(1, 1))
            XCTAssertGreaterThan(difference(empty, missing), 0.03, "\(name.rawValue)")
            _ = text
        }
        window.appearance = nil
    }

    // MARK: A cell is changed

    /// The keys of the open cell: where they go, and what is in the file after each.
    func testKeysOfAnOpenCell() throws {
        try open("a,b\n1,2\n3,4\n")
        try choose(0, 0)
        press("\r")
        XCTAssertEqual(try opened(), "1")
        XCTAssertTrue(field === window.firstResponder)
        try retype("x")
        press("\r")
        XCTAssertNil(try opened())
        XCTAssertEqual(try block(), [1, 0, 1, 0], "the cell below")
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertEqual(doc.text, "a,b\nx,2\n3,4\n")
        try begin()
        try retype("y")
        press("\t")
        XCTAssertEqual(try block(), [1, 1, 1, 1], "to the right")
        try begin()
        try retype("z")
        press("\u{19}", .shift)
        XCTAssertEqual(try block(), [1, 0, 1, 0], "to the left")
        XCTAssertEqual(doc.text, "a,b\nx,2\ny,z\n")
        try begin()
        try retype("no")
        press("\u{1b}")
        XCTAssertNil(try opened())
        XCTAssertEqual(try block(), [1, 0, 1, 0])
        XCTAssertEqual(doc.text, "a,b\nx,2\ny,z\n", "Esc")
        XCTAssertEqual(shown(1, 0), "y")
        for want in ["a,b\nx,2\ny,4\n", "a,b\nx,2\n3,4\n", "a,b\n1,2\n3,4\n"] {
            doc.undoManager.undo()
            XCTAssertEqual(doc.text, want, "one step for one cell")
        }
        XCTAssertFalse(doc.undoManager.canUndo)
        try wait("read again") { try info("ready") as? Bool == true }
        XCTAssertEqual(shown(0, 0), "1")
    }

    func testADoubleClickOpensACellAndAClickOutsideWritesIt() throws {
        try open("a,b\n1,2\n3,4\n")
        window.makeFirstResponder(table)
        click(1, 1, count: 2)
        XCTAssertEqual(try opened(), "4")
        try retype("x;\"y\"")
        click(0, 0, count: 1)
        XCTAssertNil(try opened())
        XCTAssertEqual(doc.text, "a,b\n1,2\n3,\"x;\"\"y\"\"\"\n")
        XCTAssertEqual(try block(), [0, 0, 0, 0])
        XCTAssertEqual(shown(1, 1), "x;\"y\"")
    }

    /// Both keys give the break of the file, and the field grows.
    func testBreaksOfLines() throws {
        for (end, flags) in [("\n", NSEvent.ModifierFlags.shift), ("\r\n", .option), ("\r", .shift)] {
            try open(["a,b", "1,2", "3,4", ""].joined(separator: end))
            try choose(0, 1)
            try begin()
            let height = try XCTUnwrap(field?.enclosingScrollView?.frame.height)
            press("\r", flags)
            type("x")
            press("\r", flags)
            type("y")
            XCTAssertGreaterThan(try XCTUnwrap(field?.enclosingScrollView?.frame.height), height * 2)
            press("\r")
            XCTAssertEqual(doc.text, ["a,b", "1,\"2", "x", "y\"", "3,4", ""].joined(separator: end))
            XCTAssertEqual(shown(0, 1), "2⏎x⏎y")
            try choose(0, 1)
            try begin()
            XCTAssertEqual(try opened(), ["2", "x", "y"].joined(separator: end), "real breaks")
            press("\u{1b}")
        }
    }

    /// A value that is typed as it was leaves the file alone.
    func testTheSameValueChangesNothing() throws {
        let text = "a,b\n \"1\" ,\"2\"\n\"x\ny\",\n"
        try open(text)
        for (row, column) in [(0, 0), (0, 1), (1, 0), (1, 1)] {
            try choose(row, column)
            try begin()
            let value = try XCTUnwrap(opened())
            try retype("other")
            try retype(value)
            press("\t")
            XCTAssertEqual(doc.text, text)
        }
        XCTAssertFalse(doc.undoManager.canUndo)
        XCTAssertFalse(doc.isDirty)
    }

    /// U+FEFF at the start of a cell is a character of the value like any other.
    func testTheFirstCharacterOfACellIsKept() throws {
        let mark = "\u{FEFF}", values = [mark + "x", mark, mark + mark + "y,"]
        let text = "a,b,c\n\(values[0]),\(values[1]),\"\(values[2])\"\n1,2,3\n"
        try open(text)
        for (column, value) in values.enumerated() {
            XCTAssertEqual(shown(0, column), value)
            for key in ["\r", "\t"] {
                try choose(0, column)
                try begin()
                XCTAssertEqual(field?.string, value)
                press(key)
                XCTAssertNil(try opened())
                XCTAssertEqual(doc.text, text)
                XCTAssertFalse(doc.isDirty)
            }
        }
        XCTAssertFalse(doc.undoManager.canUndo)
        for column in values.indices {
            try choose(0, column)
            try begin()
            type("z")
            press("\r")
            try wait("read again") { try info("ready") as? Bool == true }
        }
        XCTAssertEqual(doc.text, "a,b,c\n\(values[0])z,\(values[1])z,\"\(values[2])z\"\n1,2,3\n")
    }

    func testSeveralLinesArePastedIntoOneCell() throws {
        try open("a;b\r\n1;2\r\n")
        try choose(0, 0)
        try begin()
        let board = NSPasteboard.general, before = board.string(forType: .string)
        defer {
            board.clearContents()
            if let before { board.setString(before, forType: .string) }
        }
        board.clearContents()
        board.setString("x\ty\n\"z\";", forType: .string)
        try XCTUnwrap(field).selectAll(nil)
        XCTAssertTrue(NSApp.sendAction(#selector(NSText.paste(_:)), to: field, from: nil))
        press("\r")
        XCTAssertEqual(doc.text, "a;b\r\n\"x\ty\r\n\"\"z\"\";\";2\r\n")
        XCTAssertEqual(table.numberOfRows, 1)
        XCTAssertEqual(table.numberOfColumns, 2)
    }

    func testACellThatIsMissing() throws {
        try open("a,b,c,d\n1\n2,3\n")
        try choose(0, 2)
        try begin()
        XCTAssertEqual(try opened(), "")
        press("\r")
        XCTAssertEqual(doc.text, "a,b,c,d\n1\n2,3\n", "nothing typed")
        try choose(0, 2)
        try begin()
        try retype("x")
        press("\r")
        XCTAssertEqual(doc.text, "a,b,c,d\n1,,x\n2,3\n")
        XCTAssertFalse(try cell(0, 1).drawsBackground)
        XCTAssertTrue(try cell(0, 3).drawsBackground)
    }

    /// An input method: its keys are its own, and what it has not finished is not lost.
    func testAnInputMethod() throws {
        try open("a,b\n1,2\n")
        try choose(0, 0)
        try begin()
        let nowhere = NSRange(location: NSNotFound, length: 0)
        try XCTUnwrap(field).selectAll(nil)
        field?.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0), replacementRange: nowhere)
        XCTAssertTrue(try XCTUnwrap(field).hasMarkedText())
        XCTAssertEqual(doc.text, "a,b\n1,2\n")
        field?.insertText("日本", replacementRange: nowhere)
        XCTAssertEqual(try opened(), "日本")
        field?.setMarkedText("ご", selectedRange: NSRange(location: 1, length: 0), replacementRange: nowhere)
        click(0, 1, count: 1)
        XCTAssertEqual(doc.text, "a,b\n日本ご,2\n")
    }

    func testVoiceOverInAnOpenCell() throws {
        try open("id,name\n1,Ann\n")
        try choose(0, 1)
        try begin()
        let field = try XCTUnwrap(field)
        XCTAssertEqual(field.accessibilityLabel(), L("Запись 2, столбец 2, name", "Record 2, column 2, name"))
        XCTAssertEqual(field.accessibilityValue() as? String, "Ann")
        XCTAssertEqual(field.accessibilityRole(), .textArea)
        press("\u{1b}")
    }

    /// ⌘Z in the field is about what was typed there.
    func testUndoInAnOpenCell() throws {
        try open("a,b\n1,2\n")
        try choose(0, 0)
        try begin()
        type("x")
        XCTAssertEqual(try opened(), "1x")
        XCTAssertTrue(NSApp.sendAction(Selector(("undo:")), to: field, from: nil))
        XCTAssertEqual(try opened(), "1")
        press("\r")
        XCTAssertFalse(doc.isDirty)
    }

    /// The text of the record is not what the field was opened with: nothing is written, and nothing is lost.
    func testTheTextIsChangedUnderAnOpenCell() throws {
        try open("a,b\n1,2\n3,4\n")
        let board = NSPasteboard.general, before = board.string(forType: .string)
        defer {
            board.clearContents()
            if let before { board.setString(before, forType: .string) }
        }
        try choose(1, 0)
        try begin()
        try retype("typed")
        doc.editor!.textView.apply([TextEdit(NSRange(location: 4, length: 1), "100")])
        settle()
        XCTAssertEqual(try opened(), "typed", "a change above")
        doc.editor!.textView.apply([TextEdit(NSRange(location: 12, length: 1), "5")])
        settle()
        XCTAssertEqual(doc.text, "a,b\n100,2\n3,5\n")
        press("\r")
        XCTAssertEqual(doc.text, "a,b\n100,2\n3,5\n")
        XCTAssertTrue(try opened() == "typed" || board.string(forType: .string) == "typed")
        press("\u{1b}")
    }

    /// A cell that could not be written stays the only open one, with its text and the keys.
    func testAnotherCellIsNotOpenedOverOneThatIsNotWritten() throws {
        for isDoubleClick in [false, true] {
            try open("a,b\n1,2\n3,4\n")
            try choose(1, 0)
            try begin()
            try retype("typed")
            doc.editor!.textView.apply([TextEdit(NSRange(location: 8, length: 1), "5")])
            settle()
            click(1, 1, count: 1)
            XCTAssertEqual(try opened(), "typed")
            XCTAssertTrue(window.firstResponder === field, "after a click")
            if isDoubleClick {
                click(0, 1, count: 2)
            } else {
                window.makeFirstResponder(table)
                press(NSUpArrowFunctionKey)
                press("\r")
            }
            try wait("read again") { try info("ready") as? Bool == true }
            XCTAssertEqual(try opened(), "typed")
            XCTAssertEqual(fields, 1)
            XCTAssertTrue(window.firstResponder === field)
            XCTAssertEqual(doc.text, "a,b\n1,2\n5,4\n")
            press("\u{1b}")
            XCTAssertNil(try opened())
            XCTAssertEqual(fields, 0)
            // The table works as before.
            try choose(0, 0)
            try begin()
            try retype("x")
            press("\r")
            XCTAssertEqual(doc.text, "a,b\nx,2\n5,4\n")
        }
    }

    /// The record goes on behind the selected part: the cell is missing only there.
    func testAMissingCellAtTheEndOfAPart() throws {
        for (text, part, want) in [
            ("a;b;c\n1;2;3\n", "a;b;c\n1", nil), ("a;b;c\n1;2;3\n", "a;b;c\n1;", nil), ("a;b;c\n12;3\n", "a;b;c\n1", nil),
            ("a;b;c\n1\n2;3;4\n", "a;b;c\n1", "a;b;c\n1;;x\n2;3;4\n"), ("a;b;c\n1", "a;b;c\n1", "a;b;c\n1;;x"),
        ] as [(String, String, String?)] {
            try open(text, table: false)
            doc.editor!.textView.setSelectedRange(NSRange(location: 0, length: part.utf16.count))
            run("table-part")
            try wait("the table is ready") { try info("ready") as? Bool == true }
            try choose(0, 2)
            try begin()
            try retype("x")
            press("\r")
            XCTAssertEqual(doc.text, want ?? text, part)
            XCTAssertEqual(try opened(), want == nil ? "x" : nil, part)
            press("\u{1b}")
        }
    }

    /// Where the table would be read with another delimiter after the edit, the one it has is kept.
    func testTheTableKeepsItsShape() throws {
        for (text, row, column, value, want) in [
            ("a\nb\nc\n", 0, 0, "", "a\n\"\"\nc\n"), ("a\nb\nc\n", 0, 0, "x,y", "a\n\"x,y\"\nc\n"), ("a\nb\nc\n", 1, 0, "x;y", "a\nb\nx;y\n"),
            ("a|b\n1|2\n", 0, 1, "x|y,z", "a|b\n1|\"x|y,z\"\n"), ("a\tb\n1\t2\n", 0, 0, "x\ty", "a\tb\n\"x\ty\"\t2\n"),
        ] {
            try open(text)
            let size = [table.numberOfRows, table.numberOfColumns]
            try choose(row, column)
            try begin()
            try retype(value)
            press("\r")
            try wait("read again") { try info("ready") as? Bool == true }
            XCTAssertEqual([table.numberOfRows, table.numberOfColumns], size, text)
            XCTAssertEqual(shown(row, column), value.replacingOccurrences(of: "\t", with: "⇥"))
            if value != "x;y" { XCTAssertEqual(doc.text, want) }
        }
    }

    // MARK: Long characters and lines

    /// Characters of many units, and a usual text next to them.
    private static let longCharacters = ["\u{0915}\u{094D}", "\u{1F1E6}", "\u{0301}", "\u{1100}", "\u{1F468}\u{200D}", "\u{094D}\u{200C}", "字"]

    private func long(_ unit: String, _ count: Int) -> String { "a" + String(repeating: unit, count: count / unit.utf16.count) }

    private func codes(_ unit: String) -> String { unit.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ") }

    /// The text view lays its text out in pieces: only TextKit 2 does.
    private func assertTextKit2(_ message: String, line: UInt = #line) throws {
        XCTAssertNotNil(try XCTUnwrap(field, line: line).textLayoutManager, message, line: line)
    }

    /// Opened and closed, a cell changes nothing; what is typed at any place of it is in the file, and nothing else is.
    func testLongCharactersInAnOpenCell() throws {
        for unit in Self.longCharacters {
            let value = long(unit, 20_000), before = "a,b\n\(value),2\n3,4\n", name = codes(unit)
            try open(before)
            try choose(0, 0)
            try begin()
            XCTAssertTrue(try opened() == value, name)
            try assertTextKit2(name)
            press("\r")
            XCTAssertTrue(doc.text == before, name)
            XCTAssertFalse(doc.isDirty, name)
            try choose(0, 0)
            try begin()
            // Between two characters of the text, also when they are parts of one letter.
            let middle = 1 + 5_000 / unit.utf16.count * unit.utf16.count, all = value as NSString
            field?.setSelectedRange(NSRange(location: 0, length: 0))
            type("x")
            field?.setSelectedRange(NSRange(location: all.length + 1, length: 0))
            type("z")
            field?.moveLeft(nil)
            field?.moveRight(nil)
            // As the selection it may only be between letters.
            field?.insertText("y", replacementRange: NSRange(location: middle + 1, length: 0))
            let want = "x" + all.substring(to: middle) + "y" + all.substring(from: middle) + "z"
            XCTAssertTrue(try opened()?.utf16.elementsEqual(want.utf16) == true, name)
            try assertTextKit2(name)
            press("\r")
            XCTAssertTrue(doc.text.utf16.elementsEqual("a,b\n\(want),2\n3,4\n".utf16), name)
        }
    }

    /// The text of the window is in pieces too, and it is not measured as a whole: with flags that takes more than a second.
    func testLongCharactersInTheWindowWithTheValue() throws {
        for unit in Self.longCharacters {
            // Under 20 000 bytes: from there on no text is measured, whether it is in pieces or not.
            let value = long(unit, 19_000 / unit.utf8.count * unit.utf16.count), name = codes(unit)
            XCTAssertLessThan(value.utf8.count, 20_000, name)
            try open("a,b\n\(value),2\n")
            try choose(0, 0)
            let start = ProcessInfo.processInfo.systemUptime
            press(" ")
            let time = ProcessInfo.processInfo.systemUptime - start
            XCTAssertLessThan(time, 1, name)
            XCTAssertTrue((try info("whole") as? [String])?.first == value, name)
            let shown: NSTextView? = NSApp.windows.lazy.filter { $0 !== self.window && $0.isVisible }.compactMap { $0.contentView }
                .compactMap { self.find(in: $0) { $0.string == value } }.first
            // Not `string` of Swift, which is a copy without the pieces.
            let text = try XCTUnwrap(shown?.textStorage?.value(forKey: "string") as? NSString, name)
            let piece = text.paragraphRange(for: NSRange(location: 0, length: 0)).length
            // Usual letters in a line of this length stay together.
            if unit == "字" {
                XCTAssertEqual(piece, text.length, name)
            } else {
                XCTAssertLessThan(piece, text.length, name)
                // All the room there is. Measured, a letter with its accents would get a small window: this does not depend on the Mac.
                XCTAssertEqual(shown?.enclosingScrollView?.frame.size, NSSize(width: 472, height: 300), name)
            }
            // The window that is shown may take the keys from the table.
            window.makeFirstResponder(table)
            press(" ")
            XCTAssertEqual((try info("whole") as? [String])?.count, 0)
        }
    }

    /// The caret stays behind each letter that is typed into a row of flags, and Undo gives back the text and the caret.
    func testTheCaretInARowOfFlags() throws {
        let value = long("\u{1F1E6}", 60_000)
        try open("a,b\n\(value),2\n")
        try choose(0, 0)
        try begin()
        let field = try XCTUnwrap(field), start = 30_001
        field.setSelectedRange(NSRange(location: start, length: 0))
        let at = field.selectedRange().location
        var wrong = 0
        for i in 1...700 {
            type("b")
            if field.selectedRange() != NSRange(location: at + i, length: 0) { wrong += 1 }
        }
        XCTAssertEqual(wrong, 0)
        let typed = try opened()
        XCTAssertTrue(NSApp.sendAction(Selector(("undo:")), to: field, from: nil))
        XCTAssertTrue(try opened() == value)
        XCTAssertEqual(field.selectedRange(), NSRange(location: at, length: 0))
        XCTAssertTrue(NSApp.sendAction(Selector(("redo:")), to: field, from: nil))
        XCTAssertTrue(try opened() == typed)
        XCTAssertEqual(field.selectedRange().location + field.selectedRange().length, at + 700)
        try assertTextKit2("after undo and redo")
        press("\u{1b}")
        XCTAssertFalse(doc.isDirty)
    }

    /// Nothing that is asked of the field takes it over to TextKit 1.
    func testTheFieldStaysOnTextKit2() throws {
        try open("a,b\nsome text,2\n")
        try choose(0, 0)
        try begin()
        try assertTextKit2("opened")
        let field = try XCTUnwrap(field), all = NSRange(location: 0, length: 9)
        type("x")
        XCTAssertTrue(NSApp.sendAction(Selector(("undo:")), to: field, from: nil))
        try assertTextKit2("undone")
        _ = field.accessibilityValue()
        _ = field.accessibilityString(for: all)
        _ = field.accessibilityFrame(for: all)
        _ = field.accessibilityLine(for: 3)
        _ = field.accessibilityRange(forLine: 0)
        _ = field.accessibilityVisibleCharacterRange()
        try assertTextKit2("VoiceOver")
        field.setMarkedText("ご", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        _ = field.firstRect(forCharacterRange: all, actualRange: nil)
        field.unmarkText()
        try assertTextKit2("an input method")
        press("\u{1b}")
    }

    // MARK: Helpers

    /// The text view of the open cell.
    private var field: NSTextView? { find(in: wc.cover!) }
    /// So many cells are open on the screen.
    private var fields: Int {
        func count(_ view: NSView) -> Int { view.subviews.reduce(view is NSTextView ? 1 : 0) { $0 + count($1) } }
        return count(table)
    }
    private func opened() throws -> String? { try XCTUnwrap(info("open") as? [String]).first }

    /// Return on the current cell.
    private func begin(line: UInt = #line) throws {
        press("\r")
        try wait("the cell is open", line: line) { try opened() != nil }
    }

    private func type(_ text: String) { field?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }

    private func retype(_ text: String) throws {
        try XCTUnwrap(field).selectAll(nil)
        type(text)
    }

    private var table: NSTableView { find(in: wc.cover!)! }

    private func find<V: NSView>(in view: NSView, where fits: (V) -> Bool = { _ in true }) -> V? {
        for v in view.subviews {
            if let found = (v as? V).flatMap({ fits($0) ? $0 : nil }) ?? find(in: v, where: fits) { return found }
        }
        return nil
    }

    private func open(_ text: String, table: Bool = true) throws {
        let url = support.appendingPathComponent("\(UUID().uuidString).csv")
        try Data(text.utf8).write(to: url)
        app.open([url], in: wc)
        settle()
        if table { try showTable() }
    }

    private func settle() {
        wc.rootView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
    }

    private func wait(_ message: String, line: UInt = #line, until isDone: () throws -> Bool) rethrows {
        let deadline = Date().addingTimeInterval(10)
        repeat { settle() } while try !isDone() && Date() < deadline
        XCTAssertTrue(try isDone(), message, line: line)
    }

    private func waitForText(line: UInt = #line) {
        wait("the text is back", line: line) { wc.cover == nil }
    }

    private func run(_ command: String) {
        XCTAssertEqual(runtime.runCommand(pluginID: id, commandID: command, doc: doc), ZnStatus(ZN_OK), command)
        settle()
    }

    private func showTable(line: UInt = #line) throws {
        run("table")
        try wait("the table is ready", line: line) { try info("ready") as? Bool == true }
    }

    private func state() throws -> [String: Any] {
        let answer = support.appendingPathComponent("state.json")
        run("test-state:" + answer.path)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: answer)) as? [String: Any])
    }

    private func info(_ key: String) throws -> Any? { (try state()["table"] as? [String: Any])?[key] }
    private func block() throws -> [Int] { try XCTUnwrap(info("block") as? [Int]) }
    private func announced() throws -> [String] { try XCTUnwrap(state()["announced"] as? [String]) }

    private func shown(_ row: Int, _ column: Int) -> String? {
        let value = table.dataSource?.tableView?(table, objectValueFor: table.tableColumns[column], row: row)
        return (value as? NSAttributedString)?.string ?? value as? String
    }

    /// The cell as it is drawn.
    private func cell(_ row: Int, _ column: Int) throws -> NSTextFieldCell {
        // One cell draws a whole column.
        try XCTUnwrap(table.preparedCell(atColumn: column, row: row)?.copy() as? NSTextFieldCell)
    }

    /// The value and the label of a cell for VoiceOver. AppKit answers only by the names of attributes here.
    private func heard(_ row: Int, _ column: Int) -> [String] {
        let get = { (e: NSObject, name: NSAccessibility.Attribute) in e.accessibilityAttributeValue(name) }
        let rows = get(table, .children) as? NSArray, cells = (rows?[row] as? NSObject).flatMap { get($0, .children) as? NSArray }
        guard let cell = cells?[column] as? NSObject else { return [] }
        return [get(cell, .value) as? String ?? "", get(cell, .description) as? String ?? ""]
    }

    private func press(_ key: Int, _ flags: NSEvent.ModifierFlags = []) { press(String(Character(UnicodeScalar(key)!)), flags) }

    /// A key as the window gets it.
    private func press(_ key: String, _ flags: NSEvent.ModifierFlags = []) {
        window.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                          context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!)
        settle()
    }

    /// ⌘↩ as it comes from the keyboard: the plugin sees it before the menus.
    private func commandReturn() {
        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                                         context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
        settle()
    }

    private func mouse(_ type: NSEvent.EventType, _ at: NSPoint, in view: NSView, count: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(at, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
    }

    private func click(_ row: Int, _ column: Int, count: Int) {
        let r = table.frameOfCell(atColumn: column, row: row), at = NSPoint(x: r.midX, y: r.midY)
        table.mouseDown(with: mouse(.leftMouseDown, at, in: table, count: count))
        settle()
    }

    private func drag(in view: NSView, from: NSPoint, to: NSPoint, file: StaticString = #filePath, line: UInt = #line) {
        let up = mouse(.leftMouseUp, to, in: view)
        for e in [mouse(.leftMouseDragged, to, in: view), up] { NSApp.postEvent(e, atStart: false) }
        withDragDeadline(releaseAt: up.locationInWindow, in: window, file: file, line: line) {
            view.mouseDown(with: mouse(.leftMouseDown, from, in: view))
        }
        settle()
    }

    /// Makes a cell the current one.
    private func choose(_ row: Int, _ column: Int, line: UInt = #line) throws {
        window.makeFirstResponder(table)
        click(row, column, count: 1)
        XCTAssertEqual(try block(), [row, column, row, column], line: line)
    }

    /// In the middle of the lower edge of a cell, where no text is.
    private func color(_ row: Int, _ column: Int) throws -> NSColor {
        let r = table.frameOfCell(atColumn: column, row: row).insetBy(dx: 5, dy: 3)
        let image = try XCTUnwrap(table.bitmapImageRepForCachingDisplay(in: r))
        table.cacheDisplay(in: r, to: image)
        return try XCTUnwrap(image.colorAt(x: image.pixelsWide - 2, y: image.pixelsHigh - 2)?.usingColorSpace(.deviceRGB))
    }

    private func difference(_ a: NSColor, _ b: NSColor) -> CGFloat {
        max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent), abs(a.blueComponent - b.blueComponent))
    }
}
