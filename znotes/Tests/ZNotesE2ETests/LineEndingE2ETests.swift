import Foundation
import XCTest

/// Line breaks from the file to the tab, the session and back, in the real app: what is on the disk is checked byte by byte.
final class LineEndingE2ETests: XCTestCase {
    private var root: URL!
    private var tabsDirectory: URL { root.appendingPathComponent("support/session/tabs") }
    private var journal: URL { root.appendingPathComponent("support/session/session.json") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-endings-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Helpers

    private func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }

    private func launch(_ steps: [[String: Any]]) throws -> Process {
        let script = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps).write(to: script)
        let p = Process()
        p.executableURL = try binary()
        p.environment = ProcessInfo.processInfo.environment.merging([
            "ZNOTES_SUPPORT_DIR": root.appendingPathComponent("support").path, "ZNOTES_LANG": "ru", "ZNOTES_TEST_SCRIPT": script.path,
            "ZNOTES_TEST_PASTEBOARD": "znotes-endings-\(root.lastPathComponent)",
        ]) { $1 }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        return p
    }

    private func run(_ steps: [[String: Any]], line: UInt = #line) throws {
        let p = try launch(steps + [["op": "quit"]])
        let deadline = Date().addingTimeInterval(30)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL); XCTFail("the script did not finish", line: line) }
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, line: line)
    }

    /// Runs the steps, gives the session time to be written (1 s) and kills the app.
    private func runAndKill(_ steps: [[String: Any]]) throws {
        let mark = root.appendingPathComponent("mark-\(UUID().uuidString)").path
        let p = try launch(steps + [["op": "mark", "path": mark]])
        let deadline = Date().addingTimeInterval(30)
        while !FileManager.default.fileExists(atPath: mark), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: mark), "the script did not finish")
        Thread.sleep(forTimeInterval: 1.6)
        kill(p.processIdentifier, SIGKILL)
        p.waitUntilExit()
    }

    private struct Tab { let id: String, text: String, ending: String, dirty: Bool, path: String?, selection: [Int] }

    private func dump(_ steps: [[String: Any]] = []) throws -> (tabs: [Tab], title: String) {
        let url = root.appendingPathComponent("dump-\(UUID().uuidString).json")
        try run(steps + [["op": "wait", "ms": 200], ["op": "dump", "path": url.path]])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let windows = try XCTUnwrap(json["windows"] as? [[String: Any]])
        let tabs = windows.flatMap { $0["tabs"] as? [[String: Any]] ?? [] }.map {
            Tab(id: $0["id"] as? String ?? "", text: $0["text"] as? String ?? "", ending: $0["lineEnding"] as? String ?? "",
                dirty: $0["dirty"] as? Bool ?? false, path: $0["path"] as? String, selection: $0["selection"] as? [Int] ?? [])
        }
        return (tabs, windows.first?["lineEndingTitle"] as? String ?? "")
    }

    private func file(_ name: String, _ text: String, _ encoding: String.Encoding = .utf8) throws -> String {
        let url = root.appendingPathComponent(name)
        try XCTUnwrap(text.data(using: encoding)).write(to: url)
        return url.path
    }

    private func check(_ path: String, _ expected: String, _ note: String = "", line: UInt = #line) throws {
        let got = String(decoding: try Data(contentsOf: URL(fileURLWithPath: path)), as: UTF8.self)
        XCTAssertEqual(got.debugDescription, expected.debugDescription, note, line: line)
    }

    private func open(_ path: String) -> [String: Any] { ["op": "open", "path": path] }
    private func select(_ location: Int, _ length: Int = 0) -> [String: Any] { ["op": "select", "range": [location, length]] }
    private func type(_ s: String) -> [String: Any] { ["op": "type", "text": s] }
    private func command(_ name: String) -> [String: Any] { ["op": "command", "name": name] }
    private func choose(_ kind: Int) -> [String: Any] { ["op": "lineEnding", "index": kind] } // 0 LF, 1 CRLF, 2 CR
    private let save: [String: Any] = ["op": "save"]

    // MARK: Files

    /// AC-1, 3, 26, 31.
    func testSavingKeepsTheBreaksOfTheFile() throws {
        let mixed = try file("mixed.txt", "a\r\nb\nc\rd")
        try run([open(mixed), select(4), type("x"), save])
        try check(mixed, "a\r\nbx\nc\rd")

        let most = try file("most.txt", "1\r\n2\r\n3\r\n4\n5")
        XCTAssertEqual(try dump([open(most)]).title, "CRLF*")
        var shown = try dump([open(most), choose(2)])
        XCTAssertEqual(shown.title, "CR*")
        XCTAssertEqual(shown.tabs.last?.dirty, false, "choosing the kind changes no text")
        try run([open(most), choose(2), select(1), command("insertNewline:"), save])
        try check(most, "1\r\r\n2\r\n3\r\n4\n5", "one CR more")

        let clean = try file("clean.txt", "a\r\nb\r\n")
        shown = try dump([open(clean), choose(0), save])
        XCTAssertEqual(shown.title, "LF*")
        try check(clean, "a\r\nb\r\n")

        let line = try file("line.txt", "a\nb\r\nc")
        try run([open(line), select(5), ["op": "action", "name": "deleteLine:"], save])
        try check(line, "a\nb")
    }

    /// AC-6.
    func testConvertUndoAndSave() throws {
        let path = try file("a.txt", "a\r\nb\nc\rd")
        XCTAssertEqual(try dump([open(path), ["op": "convertLineEndings", "index": 0], save]).title, "LF")
        try check(path, "a\nb\nc\nd")
        let other = try file("b.txt", "a\r\nb\nc\rd")
        let shown = try dump([open(other), ["op": "convertLineEndings", "index": 0], ["op": "action", "name": "undo:"], save])
        XCTAssertEqual(shown.title, "LF*")
        try check(other, "a\r\nb\nc\rd")
    }

    /// AC-21.
    func testReloadTakesTheKindOfTheFile() throws {
        let path = try file("a.txt", "a\nb\n")
        let shown = try dump([open(path), ["op": "reload", "text": "a\r\nb\r\n"]])
        XCTAssertEqual(shown.title, "CRLF")
        XCTAssertEqual(shown.tabs.last?.text.debugDescription, "a\r\nb\r\n".debugDescription)
    }

    /// AC-27.
    func testMixedUTF16SavedUnderAnotherNameAndEncoding() throws {
        let text = "а\r\nб\nв\rг\r\n"
        let path = try file("wide.txt", "\u{FEFF}" + text, .utf16LittleEndian), copy = root.appendingPathComponent("copy.txt").path
        try run([open(path), ["op": "save-as", "path": copy]])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy)), try Data(contentsOf: URL(fileURLWithPath: path)))
        try run([open(copy), ["op": "convertEncoding", "index": 0], save])
        try check(copy, "\u{FEFF}" + text)
    }

    // MARK: Session

    /// AC-4: the kind chosen for a clean tab and for one with unsaved mixed text; the text itself.
    func testKill9KeepsBreaksAndTheChosenKind() throws {
        let clean = try file("clean.txt", "1\r\n2\n3"), edited = try file("edited.txt", "1\r\n2\n3")
        try runAndKill([open(clean), choose(2), open(edited), choose(2), select(6), type("x\ny"), ["op": "new"], choose(1), type("n\nm"), select(3)])
        let shown = try dump()
        let tabs = shown.tabs.suffix(3).map { $0 }
        XCTAssertEqual(tabs.map(\.text.debugDescription), ["1\r\n2\n3", "1\r\n2\n3x\ry", "n\r\nm"].map(\.debugDescription))
        XCTAssertEqual(tabs.map(\.ending), ["cr", "cr", "crlf"])
        XCTAssertEqual(tabs.map(\.dirty), [false, true, true])
        XCTAssertEqual(tabs[2].selection, [3, 0])
        try check(clean, "1\r\n2\n3")
        try check(edited, "1\r\n2\n3")
        // Chosen, so a file changed on the disk does not change it.
        XCTAssertEqual(try dump([["op": "select-tab", "index": 0]]).tabs.map(\.id), shown.tabs.map(\.id))
    }

    /// The session as the version before this one leaves it: LF texts in `.txt`, no new keys in the journal.
    private func playOlderVersion(_ change: (inout [String: Any]) -> String?) throws {
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        var windows = try XCTUnwrap(state["windows"] as? [[String: Any]])
        for w in windows.indices {
            var tabs = try XCTUnwrap(windows[w]["tabs"] as? [[String: Any]])
            for t in tabs.indices {
                tabs[t]["rawOffsets"] = nil
                tabs[t]["lineEndingChosen"] = nil
                if let text = change(&tabs[t]), let id = tabs[t]["id"] as? String {
                    try Data(text.utf8).write(to: tabsDirectory.appendingPathComponent(id + ".txt"))
                }
            }
            windows[w]["tabs"] = tabs
        }
        state["windows"] = windows
        try JSONSerialization.data(withJSONObject: state).write(to: journal)
    }

    private func removeNewContents() throws {
        for f in try FileManager.default.contentsOfDirectory(at: tabsDirectory, includingPropertiesForKeys: nil) where f.pathExtension == "text" {
            try FileManager.default.removeItem(at: f)
        }
    }

    /// AC-5, and the selections of the older journal, which counts a CRLF as one.
    func testSessionOfTheOlderVersion() throws {
        let path = try file("clean.txt", "a\r\nb\r\nc")
        try run([open(path), select(6), ["op": "new"], choose(1), type("a\nb\nc")])
        try removeNewContents()
        try playOlderVersion { tab in
            tab["selection"] = [4, 1]
            return tab["hasContent"] as? Bool == true ? "a\nb\nc" : nil
        }
        for start in 1...2 {
            let tabs = try dump().tabs.suffix(2).map { $0 }
            XCTAssertEqual(tabs.map(\.text.debugDescription), ["a\r\nb\r\nc", "a\r\nb\r\nc"].map(\.debugDescription), "start \(start)")
            XCTAssertEqual(tabs.map(\.selection), [[6, 1], [6, 1]], "start \(start)")
            XCTAssertEqual(tabs.map(\.dirty), [false, true])
        }
    }

    /// New version, older version, new version: nothing typed in either is lost, and no tab appears twice.
    func testBackToTheOlderVersionAndForthKeepsBothTexts() throws {
        let path = try file("a.txt", "disk"), clean = try file("b.txt", "disk")
        try runAndKill([["op": "new"], choose(1), type("new\nuntitled"), open(path), type("new\r\nfile "), open(clean), type("unsaved ")])
        // The older version: the text of the first two is typed again, the third was read from the disk and is clean.
        Thread.sleep(forTimeInterval: 0.02)
        try playOlderVersion { tab in
            guard tab["hasContent"] as? Bool == true else { return nil }
            if (tab["filePath"] as? String)?.hasSuffix("b.txt") == true {
                (tab["hasContent"], tab["isDirty"]) = (false, false)
                return nil
            }
            return tab["filePath"] == nil ? "old\nuntitled" : "old\nfile"
        }
        let first = try dump().tabs
        let texts = first.map(\.text.debugDescription)
        for expected in ["new\r\nuntitled", "new\nfile disk", "unsaved disk", "old\r\nuntitled", "old\nfile", "disk"] {
            XCTAssertEqual(texts.filter { $0 == expected.debugDescription }.count, 1, "\(expected.debugDescription) in \(texts)")
        }
        XCTAssertEqual(first.first { $0.path == path }?.text, "old\nfile", "the text of the older version stays in its tab")
        XCTAssertEqual(first.first { $0.path == clean }?.dirty, false)
        XCTAssertEqual(first.filter { $0.text == "unsaved disk" || $0.text == "new\nfile disk" }.map(\.dirty), [true, true])
        XCTAssertEqual(Set(first.map(\.id)).count, first.count, "ids do not repeat")
        for _ in 1...2 {
            let next = try dump().tabs
            XCTAssertEqual(next.map(\.id), first.map(\.id))
            XCTAssertEqual(next.map(\.text.debugDescription), texts)
        }
    }
}
