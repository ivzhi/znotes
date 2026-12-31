import Foundation
import XCTest

/// End-to-end: a file opens after a restart at the row that was at the top of the window. What is on the screen comes from
/// the views TextKit drew (`top-state`): places counted by the layout are estimates and would not show the mistake.
final class ScrollRestoreE2ETests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-scroll-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("support"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // MARK: The same row

    func testMiddleOfABigFile() throws { try checkRestarts(3, megabytes: 6, at: 0.6, wrap: true) }
    func testMiddleOfABigFileWithoutWrapping() throws { try checkRestarts(3, megabytes: 6, at: 0.6, wrap: false) }
    func testEndOfABigFile() throws { try checkRestarts(3, megabytes: 6, at: 1, wrap: true) }
    func testEndOfABigFileWithoutWrapping() throws { try checkRestarts(3, megabytes: 6, at: 1, wrap: false) }
    func testHugeFile() throws { try checkRestarts(1, megabytes: 50, at: 0.4, wrap: true) }
    func testHugeFileWithoutWrapping() throws { try checkRestarts(1, megabytes: 50, at: 0.4, wrap: false) }

    /// The caret stays at the start of the file, far from the screen.
    private func checkRestarts(_ count: Int, megabytes: Int, at place: Double, wrap: Bool, line: UInt = #line) throws {
        try settings(["wrapLines": wrap])
        let file = try bigFile(megabytes)
        let huge = megabytes > 10 // a dump has the whole text
        let dumps = { (name: String) in huge ? [] : [self.dump(name)] }
        // Not a whole row: the shift of the row counts too.
        try run([["op": "open", "path": file], ["op": "scroll", "at": place], ["op": "wait", "ms": 300],
                 ["op": "scroll-by", "size": place < 1 ? 5 : 0], ["op": "wait", "ms": 300], top("0")] + dumps("0"))
        let first = try state("0")
        XCTAssertGreaterThan(first.top[0], 10_000, line: line)
        for n in 1...count {
            try run([["op": "place-wait"], top("\(n)")] + (n < count ? [] : dumps("\(n)") + [["op": "scroll-by", "size": place < 1 ? 3 : -3], top("moved")]))
            let now = try state("\(n)")
            assertSameRow(now, first, "restart \(n)", line: line)
            assertNumbersMatch(now, "restart \(n)", line: line)
        }
        // The first scrolling moves the text by as much as the wheel turned.
        let last = try state("\(count)"), moved = try state("moved"), shift = place < 1 ? 3.0 : -3.0
        let common = Set(last.text.map { $0[0] }).intersection(moved.text.map { $0[0] })
        XCTAssertGreaterThan(common.count, 5, "the text jumped", line: line)
        for number in common {
            let y = { (s: State) in s.text.first { $0[0] == number }![1] - s.scrollY }
            XCTAssertEqual(y(last) - y(moved), shift, accuracy: 1, "line \(number)", line: line)
        }
        assertNumbersMatch(moved, "scrolled", line: line)
        if !huge { XCTAssertEqual(try frame("\(count)"), try frame("0"), "the size and the place of the window", line: line) }
    }

    /// Other rows are wrapped, but the character that started the top row is still in it.
    func testOtherWidthFontAndWrapping() throws {
        let file = try bigFile(6)
        try run([["op": "open", "path": file], ["op": "scroll", "at": 0.6], ["op": "wait", "ms": 300], top("0")])
        let first = try state("0")
        for (n, change) in [["fontSize": 19], ["fontSize": 13, "wrapLines": false], ["wrapLines": true]].enumerated() {
            try settings(change as [String: Any])
            try run([["op": "place-wait"], top("a\(n)")])
            let now = try state("a\(n)")
            XCTAssertEqual(now.top[0], first.top[0], "\(change)")
            XCTAssertLessThanOrEqual(now.top[1], first.top[1], "\(change)")
            assertNumbersMatch(now, "\(change)")
        }
        // The window gets narrower between the launches.
        let before = try state("a2")
        try editSession { session in
            var windows = session["windows"] as! [[String: Any]]
            var frame = windows[0]["frame"] as! [Double]
            frame[2] -= 250
            windows[0]["frame"] = frame
            session["windows"] = windows
        }
        try run([["op": "place-wait"], top("narrow")])
        let now = try state("narrow")
        XCTAssertEqual(now.top[0], before.top[0])
        XCTAssertLessThanOrEqual(now.top[1], before.top[1])
        assertNumbersMatch(now, "narrow")
    }

    /// Line breaks of every kind, and the tree of folders that makes the text narrower.
    func testLineBreaksAndTheTree() throws {
        for (name, ending) in [("crlf", "\r\n"), ("cr", "\r")] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("support"))
            let text = Self.lines(6).joined(separator: ending), file = path("\(name).txt")
            try Data(text.utf8).write(to: URL(fileURLWithPath: file))
            try run([["op": "open", "path": file], ["op": "tree-toggle"], ["op": "wait", "ms": 300], ["op": "scroll", "at": 0.6],
                     ["op": "wait", "ms": 300], top(name)])
            try run([["op": "place-wait"], top(name + "-after")])
            let now = try state(name + "-after")
            assertSameRow(now, try state(name), name)
            assertNumbersMatch(now, name)
            XCTAssertTrue(try Data(contentsOf: URL(fileURLWithPath: file)) == Data(text.utf8), name)
        }
    }

    // MARK: The file has changed

    func testChangedFile() throws {
        let file = try bigFile(6), lines = Self.lines(6)
        try run([["op": "open", "path": file], ["op": "scroll", "at": 0.6], ["op": "wait", "ms": 300], top("0")])
        // The line of the same number: the text moves by the ten new lines.
        try Data(((0..<10).map { "new \($0)" } + lines).joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: file))
        try run([["op": "place-wait"], top("longer")])
        let longer = try state("longer")
        XCTAssertEqual(longer.top[0], try state("0").top[0])
        assertNumbersMatch(longer, "longer")
        // Shorter than the place: its end.
        try Data(lines.prefix(2000).joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: file))
        try run([["op": "place-wait"], top("shorter")])
        let shorter = try state("shorter")
        XCTAssertEqual(shorter.text.last?[0], 1999)
        assertNumbersMatch(shorter, "shorter")
    }

    // MARK: Sessions

    /// A session of an older version and one with a damaged place: all tabs and texts, no jump.
    func testOldAndDamagedSessions() throws {
        let file = try bigFile(6)
        try run([["op": "type", "text": "no name"], ["op": "open", "path": file], ["op": "scroll", "at": 0.6], ["op": "wait", "ms": 300], top("0")])
        let damaged: [Any?] = [nil, "x", ["line": "a"], ["line": -5, "column": 0, "dy": 0], ["line": 5, "column": 0]]
        for (n, value) in damaged.enumerated() {
            try editSession { session in
                var windows = session["windows"] as! [[String: Any]]
                var tabs = windows[0]["tabs"] as! [[String: Any]]
                XCTAssertNotNil(tabs[1]["top"])
                for i in tabs.indices { tabs[i]["top"] = value }
                windows[0]["tabs"] = tabs
                session["windows"] = windows
            }
            try run([["op": "place-wait"], top("s\(n)"), dump("s\(n)")])
            let now = try state("s\(n)")
            XCTAssertGreaterThan(now.top[0], 5_000, "case \(n)") // about there: the height is all we have
            assertNumbersMatch(now, "case \(n)")
            let tabs = try XCTUnwrap(windows("s\(n)")[0]["tabs"] as? [[String: Any]])
            XCTAssertEqual(tabs.count, 2)
            XCTAssertEqual(tabs[0]["text"] as? String, "no name")
            XCTAssertTrue(try tabs[1]["text"] as? String == String(contentsOfFile: file, encoding: .utf8))
        }
    }

    /// The place of the tabs nobody looked at and of a closed window goes through further sessions unchanged.
    func testHiddenTabAndClosedWindow() throws {
        let file = try bigFile(6)
        try run([["op": "open", "path": file], ["op": "scroll", "at": 0.6], ["op": "wait", "ms": 300], top("0"), ["op": "new"], ["op": "type", "text": "x"]])
        let first = try state("0")
        try run([["op": "wait", "ms": 300]]) // the other tab is shown
        try run([["op": "wait", "ms": 300], ["op": "select-tab", "index": 0], ["op": "place-wait"], top("shown"),
                 ["op": "action", "name": "closeWindow:"], ["op": "wait", "ms": 200]], env: ["ZNOTES_TEST_ALERT_ANSWER": "closeWindowWithChangedFiles=third"])
        assertSameRow(try state("shown"), first, "the tab that was hidden")
        try run([["op": "place-wait"], top("window")])
        assertSameRow(try state("window"), first, "the window that was closed")
    }

    /// Quitting while the position is still being restored keeps it.
    func testQuitRightAfterLaunch() throws {
        let file = try bigFile(6)
        try run([["op": "open", "path": file], ["op": "scroll", "at": 0.6], ["op": "wait", "ms": 300], top("0")])
        for _ in 0..<3 { try run([]) }
        try run([["op": "place-wait"], top("1")])
        assertSameRow(try state("1"), try state("0"), "after three short launches")
    }

    // MARK: The terminal (IVZH-275)

    func testTerminalKeepsTheRow() throws { try checkTerminal(wrap: true) }
    func testTerminalKeepsTheRowWithoutWrapping() throws { try checkTerminal(wrap: false) }

    /// Opened and closed five times, the terminal leaves the text where it was, also with a height between two pixels, which
    /// a drag of its divider gave it.
    private func checkTerminal(wrap: Bool, line: UInt = #line) throws {
        try settings(["wrapLines": wrap])
        let file = path("a.txt"), text = Self.lines(1).prefix(600).joined(separator: "\n")
        try Data(text.utf8).write(to: URL(fileURLWithPath: file))
        let toggle: [String: Any] = ["op": "console-toggle"], pause: [String: Any] = ["op": "wait", "ms": 100]
        let middle = (text as NSString).range(of: "line 300 ").location
        let grow = { (by: Double) -> [String: Any] in ["op": "window-grow", "size": by] }
        // Both steps of a cycle.
        let ways: [(name: String, there: [String: Any], back: [String: Any])] = [
            ("toggle", toggle, toggle), ("new", ["op": "console-new"], toggle), ("window", grow(-120), grow(120))]
        for size in [301.25, 327.5] {
            var steps: [[String: Any]] = [["op": "open", "path": file], ["op": "panel-size", "size": size], pause, toggle, pause], names: [String] = []
            for (place, caret) in [("middle", 0), ("middle", middle), ("end", 0)] {
                for way in ways {
                    let name = "\(size)-\(place)-\(caret)-\(way.name)"
                    names.append(name)
                    steps += [["op": "select", "range": [caret, 0]]]
                    steps += place == "end" ? [["op": "scroll", "at": 1]] : [["op": "scroll-text", "range": [middle, 0]], ["op": "scroll-by", "size": 5]]
                    // The first one moves the text to a whole point.
                    steps += [pause, way.there, pause, way.back, pause, top(name + "-0")]
                    // Enough to see a drift that adds up: the check allows a tenth of a point.
                    for _ in 0..<5 { steps += [way.there, way.back] }
                    steps += [pause, top(name + "-5")]
                }
            }
            try? FileManager.default.removeItem(at: root.appendingPathComponent("support/session"))
            try run(steps, line: line)
            for name in names {
                let before = try state(name + "-0"), after = try state(name + "-5")
                XCTAssertGreaterThan(before.top[0], 200, name, line: line)
                XCTAssertEqual(after.top, before.top, name, line: line)
                XCTAssertEqual(after.y, before.y, accuracy: 0.1, name, line: line)
                XCTAssertEqual(after.scrollY, before.scrollY, accuracy: 0.1, name, line: line)
            }
        }
    }

    // MARK: Helpers

    private struct State {
        /// Line, column.
        var top: [Int]
        /// Where the top row is, relative to the edge.
        var y: Double
        var scrollY: Double
        /// Line and place.
        var text: [[Double]], numbers: [[Double]]
    }

    private func state(_ name: String) throws -> State {
        let d = try json(name + ".json"), top = try XCTUnwrap(d["top"] as? [Double])
        guard top.count == 3 else { throw CocoaError(.featureUnsupported) } // nothing on the screen
        return State(top: [Int(top[0]), Int(top[1])], y: top[2], scrollY: try XCTUnwrap(d["scrollY"] as? Double),
                     text: d["text"] as? [[Double]] ?? [], numbers: d["numbers"] as? [[Double]] ?? [])
    }

    private func assertSameRow(_ now: State, _ before: State, _ message: String, line: UInt = #line) {
        XCTAssertEqual(now.top, before.top, message, line: line)
        XCTAssertEqual(now.y, before.y, accuracy: 1, message, line: line)
    }

    /// Every line that starts below the edge has its number next to it.
    private func assertNumbersMatch(_ s: State, _ message: String, line: UInt = #line) {
        let text = s.text.filter { $0[1] > s.scrollY + 1 }
        XCTAssertGreaterThan(text.count, 5, message, line: line)
        for t in text.dropLast() {
            guard let number = s.numbers.first(where: { $0[0] == t[0] }) else { XCTFail("\(message): line \(t[0]) has no number", line: line); continue }
            XCTAssertEqual(number[1], t[1], accuracy: 1, "\(message): line \(t[0])", line: line)
        }
    }

    /// Lines of different lengths, about `megabytes` in all. Some are wrapped, one row or several.
    private static func lines(_ megabytes: Int) -> [String] {
        (0..<megabytes * 13_500).map { "line \($0) " + String(repeating: "abc def ", count: $0 * 7 % 17) }
    }

    private func bigFile(_ megabytes: Int) throws -> String {
        // A huge one repeats the same lines: making all of them takes longer than the test.
        let part = min(megabytes, 6), text = Data(Self.lines(part).joined(separator: "\n").utf8) + Data("\n".utf8)
        var data = Data()
        while data.count < megabytes * 1_000_000 { data.append(text) }
        try data.write(to: URL(fileURLWithPath: path("big.txt")))
        return path("big.txt")
    }

    private func top(_ name: String) -> [String: Any] { ["op": "top-state", "path": path(name + ".json")] }
    private func dump(_ name: String) -> [String: Any] { ["op": "dump", "path": path(name + "-dump.json")] }
    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    private func settings(_ values: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: values).write(to: URL(fileURLWithPath: path("support/settings.json")))
    }

    private func editSession(_ change: (inout [String: Any]) throws -> Void) throws {
        var session = try json("support/session/session.json")
        try change(&session)
        try JSONSerialization.data(withJSONObject: session).write(to: URL(fileURLWithPath: path("support/session/session.json")))
    }

    private func json(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path(name)))) as? [String: Any])
    }

    private func windows(_ name: String) throws -> [[String: Any]] { try XCTUnwrap(json(name + "-dump.json")["windows"] as? [[String: Any]]) }
    private func frame(_ name: String) throws -> [Double] { try XCTUnwrap(windows(name)[0]["frame"] as? [Double]) }

    private func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }

    /// Runs steps in a new process until it quits.
    private func run(_ steps: [[String: Any]], env: [String: String] = [:], line: UInt = #line) throws {
        let script = path("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps + [["op": "quit"]]).write(to: URL(fileURLWithPath: script))
        let p = Process()
        p.executableURL = try binary()
        p.environment = ProcessInfo.processInfo.environment.merging([
            "HOME": try makeTestHome(in: root), "ZNOTES_SUPPORT_DIR": path("support"), "ZNOTES_LANG": "en", "ZNOTES_TEST_SCRIPT": script,
        ]) { $1 }.merging(env) { $1 }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        let deadline = Date().addingTimeInterval(60)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if p.isRunning { reportStuck(p); killAndWait(p); return XCTFail("the script did not finish", line: line) }
        XCTAssertEqual(p.terminationStatus, 0, line: line)
    }
}
