import XCTest
@testable import ZNotesCore

final class SettingsStoreTests: XCTestCase {
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("settings.json") }
    private var writes = 0
    private var applied: [AppSettings] = []
    private var errors = 0

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        (writes, applied, errors) = (0, [], 0)
    }

    override func tearDown() {
        chmod(dir.path, 0o755)
        try? FileManager.default.removeItem(at: dir)
    }

    private func put(_ json: String) throws { try Data(json.utf8).write(to: url) }
    private func text() throws -> String { try String(contentsOf: url, encoding: .utf8) }
    private func file() throws -> JSONValue { try XCTUnwrap(SettingsFile.read(url)) }

    /// As at launch. Counts what happens from here on.
    private func start(interval: TimeInterval = 0.5) -> SettingsStore {
        let store = SettingsStore(url: url, interval: interval)
        store.start()
        store.onWrite = { [unowned self] in writes += 1 }
        store.onChange = { [unowned self] in applied.append($1) }
        store.onDelayedWriteError = { [unowned self] _ in errors += 1 }
        return store
    }

    private func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// AC-12: broken while in use, then repaired; the file is never written.
    func testBrokenFileKeepsTheSettingsUntilItIsRepaired() throws {
        try put(#"{"settingsVersion":1,"colors":{},"tabWidth":2}"#)
        let store = start()
        var changes = 0
        store.onReadabilityChange = { changes += 1 }
        for broken in [#"{"tabWidth": 8"#, "[1]", "7"] {
            try put(broken)
            store.reload()
            XCTAssertTrue(store.isUnreadable)
            XCTAssertThrowsError(try store.change([(["wrapLines"], .bool(false))]))
            store.flush()
            XCTAssertNoThrow(try store.createFileIfMissing())
            XCTAssertEqual(try text(), broken)
        }
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(store.settings.tabWidth, 2)
        XCTAssertTrue(applied.isEmpty)
        try put(#"{"settingsVersion":1,"tabWidth":8}"#)
        store.reload()
        XCTAssertFalse(store.isUnreadable)
        XCTAssertEqual(store.settings.tabWidth, 8)
        XCTAssertEqual(changes, 2)
    }

    func testBrokenFileAtLaunchGivesDefaults() throws {
        try put("{ broken")
        let store = start()
        XCTAssertTrue(store.isUnreadable)
        XCTAssertEqual(store.settings, AppSettings())
        XCTAssertEqual(try text(), "{ broken")
    }

    /// AC-13, AC-27: a deleted or emptied file comes back with everything that was in effect.
    func testMissingFileGetsAllSettingsInEffect() throws {
        for emptied in [nil, "", " \n"] {
            try put(#"{"settingsVersion":1,"tabWidth":2,"fontSize":500,"plugins":{"p":{"a":1}},"terminal":{"env":{"A":"b"}}}"#)
            let store = start()
            if let emptied { try put(emptied) } else { try FileManager.default.removeItem(at: url) }
            applied = []
            store.reload()
            XCTAssertTrue(applied.isEmpty)
            XCTAssertFalse(store.isUnreadable)
            try store.change([(["indentWithSpaces"], .bool(false)), (["wrapLines"], .bool(false))])
            let root = try file()
            XCTAssertEqual(root["settingsVersion"], .number(1))
            XCTAssertEqual(root["tabWidth"], .number(2))
            XCTAssertEqual(root["fontSize"], .number(72))
            XCTAssertEqual(root["wrapLines"], .bool(false))
            XCTAssertNotNil(root["treePageSize"])
            let restarted = SettingsStore(url: url)
            restarted.start()
            XCTAssertEqual(restarted.settings, store.settings)
            XCTAssertFalse(restarted.settings.indentWithSpaces)
            XCTAssertEqual(restarted.settings.terminal.env, ["A": "b"])
        }
    }

    /// A launch with an empty file must not leave one that looks like the file of an older build.
    func testEmptyFileAtLaunchIsNotMigratedLater() throws {
        try put("")
        try start().change([(["indentWithSpaces"], .bool(false))])
        let restarted = SettingsStore(url: url)
        restarted.start()
        XCTAssertFalse(restarted.settings.indentWithSpaces)
    }

    func testChangeKeepsForeignKeysAndTakesWhatIsInTheFileNow() throws {
        try put(#"{"settingsVersion":1,"x":1,"plugins":{"p":{"a":1}},"tabWidth":4}"#)
        let store = start()
        try put(#"{"settingsVersion":1,"x":2,"plugins":{"p":{"a":1}},"tabWidth":8}"#)
        try store.change([(["terminal", "shell"], .string("/bin/sh"))])
        XCTAssertEqual(store.settings.tabWidth, 8)
        XCTAssertEqual(store.settings.terminal.shell, "/bin/sh")
        let root = try file()
        XCTAssertEqual(root["x"], .number(2))
        XCTAssertEqual(root["plugins"]?["p"]?["a"], .number(1))
        XCTAssertEqual(applied.count, 1)
        store.reload() // our own write
        XCTAssertEqual(applied.count, 1)
    }

    func testTwentyChangesInASecondAreWrittenAtMostThreeTimes() throws {
        let store = start()
        let began = Date()
        for i in 1...20 {
            try store.change([(["fontSize"], .number(Double(10 + i)))])
            XCTAssertEqual(store.settings.fontSize, Double(10 + i), "in effect at once")
            spin(0.045)
        }
        // A write at once and one every 0.5 s until the last change is in the file: 3 for a second. A busy machine takes
        // longer for the changes and may write more often.
        let took = Date().timeIntervalSince(began)
        // The last write is due 0.5 s after the last change at the latest. macOS may fire the timers of a test process
        // late: a timer of the test, due no earlier than the one of the store, is late with it.
        var due = false
        let timer = Timer(timeInterval: 0.5, repeats: false) { _ in due = true }
        RunLoop.main.add(timer, forMode: .common)
        let end = Date().addingTimeInterval(60)
        while !due, Date() < end { spin(0.05) }
        XCTAssertTrue(due)
        XCTAssertLessThanOrEqual(writes, 2 + Int(took / 0.5), "\(took) s")
        XCTAssertEqual(try file()["fontSize"], .number(30))
        XCTAssertEqual(applied.count, 20)
    }

    func testFlushWritesTheLastValueAtOnce() throws {
        let store = start(interval: 60)
        for i in 1...20 { try store.change([(["fontSize"], .number(Double(10 + i)))]) }
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(try file()["fontSize"], .number(11))
        store.flush()
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(try file()["fontSize"], .number(30))
        store.flush()
        XCTAssertEqual(writes, 2)
    }

    func testWaitingEditsStayOverAnOutsideChangeAndWaitForARepair() throws {
        let store = start(interval: 60)
        try store.change([(["tabWidth"], .number(2))])
        try store.change([(["fontSize"], .number(20))])
        try put(#"{"settingsVersion":1,"fontSize":11,"tabWidth":8}"#)
        store.reload()
        XCTAssertEqual(store.settings.fontSize, 20)
        XCTAssertEqual(store.settings.tabWidth, 8)
        try put("{")
        store.flush()
        XCTAssertEqual(store.settings.fontSize, 20)
        XCTAssertEqual(try text(), "{")
        try put(#"{"settingsVersion":1,"wrapLines":false}"#)
        store.reload()
        store.flush()
        XCTAssertEqual(try file(), .object(["settingsVersion": .number(1), "wrapLines": .bool(false), "fontSize": .number(20)]))
        XCTAssertEqual(errors, 0)
    }

    /// AC-23: the file and its folder are protected.
    func testFailedWriteBringsTheSavedValuesBack() throws {
        try XCTSkipIf(getuid() == 0)
        let store = start(interval: 60)
        try store.change([(["tabWidth"], .number(2))])
        try store.change([(["tabWidth"], .number(8))]) // waits
        chmod(url.path, 0o444)
        chmod(dir.path, 0o555)
        store.flush()
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(store.settings.tabWidth, 2)

        let another = SettingsStore(url: url)
        another.start()
        XCTAssertThrowsError(try another.change([(["tabWidth"], .number(3))])) {
            guard case SettingsFile.UpdateError.writeFailed(let why) = $0 else { return XCTFail("\($0)") }
            XCTAssertTrue($0.localizedDescription.contains(why))
        }
        XCTAssertEqual(another.settings.tabWidth, 2)
    }

    /// AC-14, AC-15.
    func testValuesOutOfRangeAreLimitedAndTheFileStays() throws {
        let json = #"{"settingsVersion":1,"colors":{},"recentFilesLimit":-1,"fontSize":500,"tabWidth":99}"#
        try put(json)
        let s = start().settings
        XCTAssertEqual([s.recentFilesLimit, Int(s.fontSize), s.tabWidth], [0, 72, 16])
        XCTAssertEqual(try text(), json)
        try put(#"{"recentFilesLimit":1000,"fontSize":2,"tabWidth":"x"}"#)
        let t = AppSettings.load(from: url)
        XCTAssertEqual([t.recentFilesLimit, Int(t.fontSize), t.tabWidth], [100, 6, 4])
    }

    func testTextMargin() throws {
        XCTAssertEqual(AppSettings().textMargin, 9)
        for (value, margin) in ["-1": 0, "401": 400, "0": 0, "60": 60, "\"x\"": 9, "null": 9] {
            let json = #"{"settingsVersion":1,"colors":{},"tabWidth":2,"textMargin":\#(value)}"#
            try put(json)
            let s = start().settings
            XCTAssertEqual([s.textMargin, s.tabWidth], [margin, 2], value)
            XCTAssertEqual(try text(), json)
        }
    }

    /// Wide margins leave 160 points for the text, but a small one never changes.
    func testMarkdownWidth() throws {
        XCTAssertNil(AppSettings().markdownWidth)
        func read(_ keys: String) throws -> AppSettings { try JSONDecoder().decode(AppSettings.self, from: Data("{\"limitMarkdownWidth\":true\(keys)}".utf8)) }
        for (keys, unit, value) in [("", AppSettings.MarkdownWidthUnit.characters, 80), (#","markdownWidthUnit":"percent""#, .percent, 60),
                                    (#","markdownWidthUnit":"lines","markdownWidthCharacters":39"#, .characters, 40), (#","markdownWidthCharacters":201"#, .characters, 200),
                                    (#","markdownWidthUnit":"percent","markdownWidthPercent":19"#, .percent, 20),
                                    (#","markdownWidthUnit":"percent","markdownWidthPercent":101"#, .percent, 100)] {
            let width = try XCTUnwrap(read(keys).markdownWidth, keys)
            XCTAssertEqual(width.unit, unit, keys)
            XCTAssertEqual(width.value, value, keys)
        }
        // The other unit keeps its number.
        var s = try read(#","markdownWidthCharacters":100,"markdownWidthPercent":50"#)
        s.markdownWidthUnit = .percent
        XCTAssertEqual(s.markdownWidth?.value, 50)
        s.markdownWidthUnit = .characters
        XCTAssertEqual(s.markdownWidth?.value, 100)
    }

    func testTextMarginInANarrowWindow() {
        for (margin, width, expected) in [(400, 1_000.0, 400.0), (400, 959, 399), (400, 500, 170), (400, 178, 9), (400, 0, 9),
                                          (60, 280, 60), (60, 279, 59), (9, 100, 9), (3, 0, 3), (0, 500, 1), (0, 0, 1)] {
            XCTAssertEqual(AppSettings.effectiveTextMargin(margin, width: width), expected, "\(margin) in \(width)")
        }
    }

    func testSmallerLimitShortensTheRecentFiles() {
        var recent = RecentFiles(paths: ["/a", "/b", "/c"], limit: 3)
        recent.limit = 2
        XCTAssertEqual(recent.paths, ["/a", "/b"])
        recent.limit = 5
        XCTAssertEqual(recent.paths, ["/a", "/b"])
    }
}
