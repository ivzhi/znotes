import Foundation
import XCTest

/// End-to-end: run the real app, type into tabs, `kill -9` it, start it again and inspect what it restored.
///
/// Requires the `znotes` binary (built by `swift build` / `make test`). Set `ZNOTES_BINARY` to test another build.
/// The test fails rather than skips when `ZNOTES_E2E_REQUIRED=1` (CI).
final class SessionRestoreE2ETests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        // .build/<config>/znotesPackageTests.xctest → .build/<config>/znotes
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }

    private func launch(_ extraEnv: [String: String]) throws -> Process {
        let p = Process()
        p.executableURL = try binary()
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_SUPPORT_DIR"] = root.appendingPathComponent("support").path
        env["ZNOTES_LANG"] = "ru"
        extraEnv.forEach { env[$0.key] = $0.value }
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        return p
    }

    private func writeScript(_ steps: [[String: Any]]) throws -> String {
        let url = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps).write(to: url)
        return url.path
    }

    private func waitFor(_ path: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: path) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    private func killHard(_ p: Process) {
        kill(p.processIdentifier, SIGKILL)
        p.waitUntilExit()
        XCTAssertEqual(p.terminationReason, .uncaughtSignal)
    }

    /// Starts the app again, lets it restore the session and returns its dump.
    private func restoredTabs() throws -> [[String: Any]] {
        let dump = root.appendingPathComponent("dump-\(UUID().uuidString).json")
        let p = try launch(["ZNOTES_TEST_DUMP": dump.path])
        let deadline = Date().addingTimeInterval(30)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { p.terminate(); XCTFail("restore run did not finish") }
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: dump)) as? [String: Any]
        let windows = json?["windows"] as? [[String: Any]] ?? []
        return windows.flatMap { $0["tabs"] as? [[String: Any]] ?? [] }
    }

    private func cp1251(_ s: String) -> Data {
        s.replacingOccurrences(of: "\n", with: "\r\n").data(using: .windowsCP1251)!
    }

    func testSaveLineEndingRoundTrip() throws {
        let file = root.appendingPathComponent("endings.txt")
        try Data("a\nb\n".utf8).write(to: file)
        let choices = [(2, "\r"), (1, "\r\n"), (0, "\n"), (1, "\r\n"), (2, "\r"), (0, "\n")]
        for (index, separator) in choices {
            let script = try writeScript([
                ["op": "open", "path": file.path],
                ["op": "lineEnding", "index": index],
                ["op": "convertLineEndings", "index": index],
                ["op": "save"],
                ["op": "quit"]
            ])
            let app = try launch(["ZNOTES_TEST_SCRIPT": script])
            let deadline = Date().addingTimeInterval(15)
            while app.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            if app.isRunning { killHard(app); return XCTFail("Save did not finish") }
            XCTAssertEqual(app.terminationStatus, 0)
            XCTAssertEqual(try Data(contentsOf: file), Data("a\(separator)b\(separator)".utf8))
        }
    }

    /// FR-38: a clean tab saved with ⌘S does not rewrite the file, so mixed line endings stay as they were.
    func testSaveWithoutEditsLeavesFileUntouched() throws {
        let file = root.appendingPathComponent("mixed.txt")
        let original = "первая\r\nвторая\nтретья\r".data(using: .windowsCP1251)!
        try original.write(to: file)
        let script = try writeScript([["op": "open", "path": file.path], ["op": "save"], ["op": "quit"]])
        let app = try launch(["ZNOTES_TEST_SCRIPT": script])
        let deadline = Date().addingTimeInterval(15)
        while app.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if app.isRunning { killHard(app); return XCTFail("Save did not finish") }
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testKill9KeepsUntitledAndUnsavedTabs() throws {
        let file = root.appendingPathComponent("заметка.txt")
        let original = cp1251("первая строка\nвторая строка\n")
        try original.write(to: file)
        let typed = root.appendingPathComponent("typed").path
        let script = try writeScript([
            ["op": "type", "text": "Безымянная вкладка 1", "intervalMs": 5],
            ["op": "new"],
            ["op": "type", "text": "Вторая безымянная\nс двумя строками", "intervalMs": 5],
            ["op": "open", "path": file.path],
            ["op": "type", "text": "ПРАВКА ", "intervalMs": 5],
            ["op": "mark", "path": typed],
        ])
        let app = try launch(["ZNOTES_TEST_SCRIPT": script])
        XCTAssertTrue(waitFor(typed, timeout: 30), "script did not finish")
        Thread.sleep(forTimeInterval: 1.6) // > session write delay (1 s)
        killHard(app)

        XCTAssertEqual(try Data(contentsOf: file), original, "the file on disk is not overwritten without the user's command")

        let tabs = try restoredTabs()
        let texts = tabs.compactMap { $0["text"] as? String }
        XCTAssertEqual(tabs.count, 3, "all tabs restored: \(texts)")
        XCTAssertEqual(tabs.map { $0["unsavedMark"] as? Bool }, [true, true, true], "the red dots are back")
        XCTAssertTrue(texts.contains("Безымянная вкладка 1"), "\(texts)")
        XCTAssertTrue(texts.contains("Вторая безымянная\nс двумя строками"), "\(texts)")
        let fileTab = try XCTUnwrap(tabs.first { ($0["path"] as? String) == file.path })
        XCTAssertEqual(fileTab["text"] as? String, "ПРАВКА первая строка\r\nвторая строка\r\n")
        XCTAssertEqual(fileTab["dirty"] as? Bool, true, "restored edits stay unsaved")
        XCTAssertEqual(fileTab["encoding"] as? String, "windows1251")
        XCTAssertEqual(fileTab["lineEnding"] as? String, "crlf")
        XCTAssertEqual((fileTab["selection"] as? [Int])?.first, 7, "caret restored after the typed text")
    }

    /// Typing never stops; the crash may cost at most ~1 s of input.
    func testKill9DuringContinuousTypingLosesAtMostOneSecond() throws {
        let chunks = (0..<12).map { i in String(repeating: Character(UnicodeScalar(UInt8(97 + i))), count: 40) }
        var steps: [[String: Any]] = []
        for (i, c) in chunks.enumerated() {
            steps.append(["op": "type", "text": c, "intervalMs": 10])
            steps.append(["op": "mark", "path": root.appendingPathComponent("chunk-\(i)").path])
        }
        let app = try launch(["ZNOTES_TEST_SCRIPT": try writeScript(steps)])
        XCTAssertTrue(waitFor(root.appendingPathComponent("chunk-2").path, timeout: 30))
        Thread.sleep(forTimeInterval: 1.5) // the app is typing: the kill must come in the middle of it
        let killedAt = Date().timeIntervalSince1970
        killHard(app)

        var mustSurvive = 0 // chunks finished more than 1.2 s before the kill
        for i in chunks.indices {
            let mark = root.appendingPathComponent("chunk-\(i)")
            guard let s = try? String(contentsOf: mark, encoding: .utf8), let t = Double(s) else { break }
            if t <= killedAt - 1.2 { mustSurvive = i + 1 }
        }
        XCTAssertGreaterThan(mustSurvive, 0)
        let full = chunks.joined()
        let restored = try restoredTabs().first?["text"] as? String ?? ""
        XCTAssertTrue(full.hasPrefix(restored), "restored text is an exact prefix of what was typed")
        XCTAssertGreaterThanOrEqual(restored.count, mustSurvive * 40,
                                    "everything typed more than ~1 s before the crash is restored")
    }

    /// Runs steps in a new process until it quits.
    private func runToEnd(_ steps: [[String: Any]], env: [String: String] = [:], file: StaticString = #filePath, line: UInt = #line) throws {
        let app = try launch(env.merging(["ZNOTES_TEST_SCRIPT": try writeScript(steps + [["op": "quit"]])]) { $1 })
        let deadline = Date().addingTimeInterval(60)
        while app.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if app.isRunning { killHard(app); return XCTFail("the script did not finish", file: file, line: line) }
        XCTAssertEqual(app.terminationStatus, 0, file: file, line: line)
    }

    /// Restores a clean tab, waits until it is shown without its file, makes the file readable again and saves.
    private func saveAfterFailedRead(_ file: URL, breakFile: () throws -> Void, repair: @escaping () throws -> Void) throws -> [String: Any] {
        try runToEnd([["op": "open", "path": file.path]])
        try breakFile()
        defer { try? repair() }
        let shown = root.appendingPathComponent("shown").path, after = root.appendingPathComponent("after.json")
        let app = try launch(["ZNOTES_TEST_SCRIPT": try writeScript([
            // The pause: the test repairs the file, and znotes, which looks for it every second, may read it before ⌘S.
            ["op": "mark", "path": shown], ["op": "wait", "ms": 1500], ["op": "save"],
            ["op": "dump", "path": after.path], ["op": "quit"],
        ])])
        XCTAssertTrue(waitFor(shown, timeout: 30))
        try repair()
        let deadline = Date().addingTimeInterval(30)
        while app.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if app.isRunning { killHard(app); XCTFail("Save did not finish") }
        let windows = try json(after)["windows"] as? [[String: Any]]
        return try XCTUnwrap((windows?.first?["tabs"] as? [[String: Any]])?.first)
    }

    /// No access to the file at launch, then it is given back: ⌘S used to write the empty tab over the file.
    func testSaveKeepsAFileThatCouldNotBeRead() throws {
        let file = root.appendingPathComponent("private.txt")
        try Data("важный текст\n".utf8).write(to: file)
        func permissions(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        }
        let tab = try saveAfterFailedRead(file, breakFile: { try permissions(0) }, repair: { try permissions(0o644) })
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "важный текст\n")
        XCTAssertEqual(tab["text"] as? String, "важный текст\n", "the tab has read its file")
        XCTAssertEqual(tab["dirty"] as? Bool, false)
    }

    /// The file is there at launch and gone when its background tab is shown (a disk that was disconnected).
    func testSaveKeepsAFileThatWasAwayWhenItsTabWasShown() throws {
        let file = root.appendingPathComponent("disk.txt"), other = root.appendingPathComponent("other.txt")
        try Data("на диске\n".utf8).write(to: file)
        try Data("другой\n".utf8).write(to: other)
        try runToEnd([["op": "open", "path": file.path], ["op": "open", "path": other.path]])
        try runToEnd([
            ["op": "remove-file", "path": file.path], ["op": "select-tab", "index": 0],
            ["op": "write-file", "path": file.path, "text": "на диске\n"], ["op": "save"],
        ])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "на диске\n")
    }

    /// Text typed instead of an unread file survives another restart, and does not replace the file without a question.
    func testTextTypedInAnUnreadTabNeverReplacesTheFile() throws {
        let file = root.appendingPathComponent("disk.txt"), other = root.appendingPathComponent("other.txt")
        try Data("на диске\n".utf8).write(to: file)
        try Data("другой\n".utf8).write(to: other)
        try runToEnd([["op": "open", "path": file.path], ["op": "open", "path": other.path]])
        try runToEnd([
            ["op": "remove-file", "path": file.path], ["op": "select-tab", "index": 0], ["op": "type", "text": "набрано"],
            ["op": "write-file", "path": file.path, "text": "на диске\n"],
        ])
        let after = root.appendingPathComponent("after.json")
        for (answer, onDisk) in [("second", "на диске\n"), ("first", "набрано")] {
            try runToEnd([["op": "save"], ["op": "wait", "ms": 200], ["op": "dump", "path": after.path]],
                         env: ["ZNOTES_TEST_ALERT_ANSWER": "overwrite=" + answer])
            XCTAssertEqual(try json(after)["alerts"] as? [String], ["overwrite"])
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), onDisk)
            let tabs = (try json(after)["windows"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]] ?? []
            XCTAssertEqual(tabs.map { $0["text"] as? String }, ["набрано", "другой\n"])
            XCTAssertEqual(tabs.map { $0["dirty"] as? Bool }, [answer == "second", false])
        }
    }

    /// A disk that is away at launch: its clean tab is not restored, so there is nothing to save over the file.
    func testCleanTabOfAMissingFileIsNotRestored() throws {
        let file = root.appendingPathComponent("away.txt"), text = "на внешнем диске\n"
        try Data(text.utf8).write(to: file)
        try runToEnd([["op": "open", "path": file.path]])
        try FileManager.default.removeItem(at: file)
        let after = root.appendingPathComponent("after.json")
        // The new empty tab is not saved here: ⌘S would open the save panel.
        // The message comes a moment after the window; only then is the disk back.
        try runToEnd([["op": "notice-wait", "text": "away.txt"], ["op": "write-file", "path": file.path, "text": text], ["op": "dump", "path": after.path]])
        let tabs = (try json(after)["windows"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]] ?? []
        XCTAssertEqual(tabs.count, 1)
        XCTAssertNil(tabs.first?["path"])
        XCTAssertEqual(try json(after)["alerts"] as? [String], [], "the message asks nothing")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
    }

    private func json(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// A 50 MB file of one line: the caret in its middle is on the screen after a restart, and typing goes there.
    func testOneLineFileRestoresCaretInTheMiddle() throws {
        let file = root.appendingPathComponent("line.txt")
        let words = Data("the quick brown fox jumps over the lazy dog, ".utf8)
        var data = Data(capacity: 51 << 20)
        while data.count < 50 << 20 { data.append(words) }
        try data.write(to: file)
        let caret = 25_000_000
        let before = root.appendingPathComponent("before.json"), after = root.appendingPathComponent("after.json")
        let typed = root.appendingPathComponent("typed.json")
        try runToEnd([
            ["op": "open", "path": file.path], ["op": "select", "range": [caret - 1, 0]],
            ["op": "command", "name": "moveRight:"], // scrolls to the caret
            ["op": "wait", "ms": 300], ["op": "view-state", "path": before.path],
        ])
        try runToEnd([
            ["op": "place-wait"], ["op": "view-state", "path": after.path],
            ["op": "type", "text": "МЕТКА"], ["op": "wait", "ms": 300], ["op": "view-state", "path": typed.path],
        ])
        let start = try json(before)
        XCTAssertEqual(start["caretVisible"] as? Bool, true)
        let state = try json(after)
        XCTAssertEqual(state["length"] as? Int, data.count)
        XCTAssertEqual(state["selection"] as? [Int], [caret, 0])
        XCTAssertEqual(state["caretVisible"] as? Bool, true, "before: \(start), after: \(state)")
        let end = try json(typed)
        XCTAssertEqual(end["selection"] as? [Int], [caret + 5, 0])
        XCTAssertEqual(end["before"] as? String, String(decoding: data[(caret - 35)..<caret], as: UTF8.self) + "МЕТКА")
        XCTAssertEqual(end["caretVisible"] as? Bool, true)
        XCTAssertEqual(try Data(contentsOf: file), data, "the file changes only on the user's command")
    }

    /// An ordinary big file scrolled away from the caret does not go to it after a restart, though the caret is near by
    /// the measure of the file.
    func testBigFileDoesNotJumpToTheCaret() throws {
        let file = root.appendingPathComponent("big.txt")
        try Data((0..<120_000).map { "line \($0) of an ordinary file, not a long one\n" }.joined().utf8).write(to: file)
        let before = root.appendingPathComponent("before.json"), after = root.appendingPathComponent("after.json")
        let top = { (n: Int) in self.root.appendingPathComponent("top-\(n).json") }
        // The middle of the scroll bar is TextKit's estimate, from 2 797 000 to 2 842 000 so far: about 10 % farther than
        // the caret, which is within the 15 % that count as "near" for a file with a long line.
        let caret = 2_550_000
        try runToEnd([
            ["op": "open", "path": file.path], ["op": "select", "range": [caret, 0]], ["op": "scroll", "at": 0.5],
            ["op": "wait", "ms": 300], ["op": "view-state", "path": before.path], ["op": "top-state", "path": top(0).path],
        ])
        try runToEnd([["op": "place-wait"], ["op": "view-state", "path": after.path], ["op": "top-state", "path": top(1).path]])
        let start = try XCTUnwrap(json(before)["drawn"] as? [Int]), end = try XCTUnwrap(json(after)["drawn"] as? [Int])
        XCTAssertGreaterThan(try XCTUnwrap(start.first), caret + 100_000)
        let rows = try (0...1).map { try XCTUnwrap(json(top($0))["top"] as? [Double]) }
        XCTAssertEqual(rows[1].prefix(2), rows[0].prefix(2), "the same row at the top; before: \(start), after: \(end)")
    }

    /// IVZH-84: the numbers belong to the lines next to them right after a restart and after scrolling from there.
    func testLineNumbersMatchTheTextAfterRestartAndJumps() throws {
        let file = root.appendingPathComponent("numbers.txt")
        try Data((0..<120_000).map { "line \($0) " + String(repeating: "abc def ", count: $0 * 7 % 13) + "\n" }.joined().utf8).write(to: file)
        for wrap in [true, false] {
            let run = { (n: Int) in self.root.appendingPathComponent("top-\(wrap)-\(n).json") }
            try runToEnd((wrap ? [] : [["op": "action", "name": "toggleWrapLines:"]]) + [
                ["op": "open", "path": file.path], ["op": "scroll", "at": wrap ? 0.6 : 0.3], ["op": "wait", "ms": 300],
            ])
            try runToEnd([["op": "place-wait"], ["op": "top-state", "path": run(0).path]] + (1...42).flatMap { n -> [[String: Any]] in
                // Six steps from the restored place, then 36 jumps.
                if n > 6 { return [["op": "scroll", "at": Double(n * 37 % 101) / 101], ["op": "top-state", "path": run(n).path]] }
                return [["op": "command", "name": n % 2 == 0 ? "scrollPageDown:" : "scrollLineDown:"], ["op": "wait", "ms": 100],
                        ["op": "top-state", "path": run(n).path]]
            })
            for n in 0...42 {
                let state = try json(run(n)), y = try XCTUnwrap(state["scrollY"] as? Double)
                // Not the first row: views stand at whole pixels, so one cut by the edge may count as visible or not.
                let lines = { (key: String) in (state[key] as? [[Double]] ?? []).filter { $0[1] > y + 1 } }
                let text = lines("text"), numbers = lines("numbers")
                XCTAssertGreaterThan(text.count, 5, "wrap \(wrap), step \(n)")
                if n <= 6 { XCTAssertGreaterThan(text.first?[0] ?? 0, 10_000, "wrap \(wrap), step \(n)") }
                for t in text.prefix(text.count - 1) {
                    let number = numbers.first { $0[0] == t[0] }
                    XCTAssertEqual(try XCTUnwrap(number, "wrap \(wrap), step \(n): line \(t[0]) has no number")[1], t[1], accuracy: 1)
                }
            }
        }
    }

    /// The way the editor divides a long line never gets into the file or the session.
    func testOneLineFileIsSavedByteForByte() throws {
        let file = root.appendingPathComponent("line.json")
        let original = "[" + String(repeating: #"{"имя":"значение","n":[1,2,3],"e":"😀"},"#, count: 60_000) + "0]"
        try Data(original.utf8).write(to: file)
        try runToEnd([["op": "open", "path": file.path], ["op": "wait", "ms": 200]])
        XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8))
        XCTAssertTrue(try restoredTabs().first { $0["path"] as? String == file.path }?["text"] as? String == original)

        let caret = 1_000_000
        try runToEnd([["op": "select", "range": [caret, 0]], ["op": "type", "text": "правка", "intervalMs": 2], ["op": "save"]])
        let expected = (original as NSString).replacingCharacters(in: NSRange(location: caret, length: 0), with: "правка")
        XCTAssertTrue(try Data(contentsOf: file) == Data(expected.utf8))
        XCTAssertTrue(try restoredTabs().first { $0["path"] as? String == file.path }?["text"] as? String == expected)
    }

    func testNormalQuitRestoresWithoutAsking() throws {
        let done = root.appendingPathComponent("done").path
        let app = try launch(["ZNOTES_TEST_SCRIPT": try writeScript([
            ["op": "type", "text": "до выхода"],
            ["op": "mark", "path": done],
        ])])
        XCTAssertTrue(waitFor(done, timeout: 30))
        app.terminate() // SIGTERM right away, before the 1 s timer: AppKit flushes on terminate
        let deadline = Date().addingTimeInterval(10)
        while app.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if app.isRunning { kill(app.processIdentifier, SIGKILL) }
        let texts = try restoredTabs().compactMap { $0["text"] as? String }
        XCTAssertEqual(texts, ["до выхода"])
    }

    /// ⌘Q goes through applicationShouldTerminate: no "save?" question, everything is restored next time.
    func testQuitCommandRestoresWithoutAsking() throws {
        let file = root.appendingPathComponent("файл.txt")
        try Data("на диске\n".utf8).write(to: file)
        let app = try launch(["ZNOTES_TEST_SCRIPT": try writeScript([
            ["op": "type", "text": "безымянная"],
            ["op": "open", "path": file.path],
            ["op": "type", "text": "правка "],
            ["op": "quit"], // NSApp.terminate, same as ⌘Q; right away, before the 1 s timer
        ])])
        let deadline = Date().addingTimeInterval(30)
        while app.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertFalse(app.isRunning, "quit must not stop at a question")
        if app.isRunning { kill(app.processIdentifier, SIGKILL) }
        XCTAssertEqual(app.terminationReason, .exit)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "на диске\n", "quit does not save files")
        let tabs = try restoredTabs()
        XCTAssertEqual(tabs.compactMap { $0["text"] as? String }.sorted(), ["безымянная", "правка на диске\n"])
        XCTAssertEqual(tabs.first { ($0["path"] as? String) == file.path }?["dirty"] as? Bool, true)
    }
}
