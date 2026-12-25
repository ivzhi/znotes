import XCTest
@testable import ZNotesCore

final class SessionStoreTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-session-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testRoundTrip() throws {
        let store = SessionStore(directory: dir, fullSync: false)
        let untitled = TabState(untitledNumber: 1, isDirty: true, hasContent: true, selection: [3, 2], scrollY: 120)
        let file = TabState(filePath: "/tmp/a.txt", isDirty: false, hasContent: false, encoding: .windows1251, lineEnding: .crlf)
        let state = SessionState(windows: [WindowState(frame: [10, 20, 800, 600], tabs: [untitled, file], activeTabIndex: 1,
                                                       bottomPanel: PanelState(collapsed: false, size: 180))],
                                 activeWindowIndex: 0)
        try store.write(SessionSnapshot(state: state, changedContents: [untitled.id: "привет\nмир"], liveContentIDs: [untitled.id]))

        let loaded = SessionStore(directory: dir).load()
        XCTAssertEqual(loaded.state, state)
        XCTAssertEqual(loaded.contents[untitled.id], "привет\nмир")
        XCTAssertTrue(loaded.orphans.isEmpty)
        XCTAssertFalse(loaded.recoveredFromCorruption)
    }

    /// A tab without the place or with a damaged one keeps the session; a good one comes back as it was.
    func testTopOfATab() throws {
        let store = SessionStore(directory: dir, fullSync: false)
        let top = ScrollAnchor(line: 14_529, column: 160, dy: 7.5)
        let tab = TabState(untitledNumber: 1, isDirty: true, hasContent: true, scrollY: 120, top: top)
        try store.write(SessionSnapshot(state: SessionState(windows: [WindowState(tabs: [tab])]), changedContents: [tab.id: "text"], liveContentIDs: [tab.id]))
        XCTAssertEqual(store.load().state.windows.first?.tabs, [tab])
        let journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.journalURL)) as? [String: Any])
        let wrong: [Any?] = [nil, NSNull(), "x", 5, [1, 2], [:] as [String: Any], ["line": 1, "column": 2], ["line": "1", "column": 2, "dy": 0],
                             ["line": -1, "column": 0, "dy": 0], ["line": 1, "column": -2, "dy": 0], ["line": 1.5, "column": 0, "dy": 0],
                             ["line": 1, "column": 0, "dy": 1e300]]
        for value in wrong {
            var changed = journal
            var window = (journal["windows"] as! [[String: Any]])[0]
            var tabs = window["tabs"] as! [[String: Any]]
            tabs[0]["top"] = value
            window["tabs"] = tabs
            changed["windows"] = [window]
            try JSONSerialization.data(withJSONObject: changed).write(to: store.journalURL)
            let loaded = store.load()
            var expected = tab
            expected.top = nil
            XCTAssertFalse(loaded.recoveredFromCorruption, "\(String(describing: value))")
            XCTAssertEqual(loaded.state.windows.first?.tabs, [expected], "\(String(describing: value))")
            XCTAssertEqual(loaded.contents[tab.id], "text")
        }
    }

    /// A session without the tree or with a damaged one opens with all its tabs (criterion of the folder tree).
    func testTreeOfAWindow() throws {
        let store = SessionStore(directory: dir, fullSync: false)
        let tab = TabState(untitledNumber: 1, isDirty: true, hasContent: true)
        let tree = TreeState(collapsed: false, width: 333, expanded: ["/a", "/a/b"], openedLast: false)
        try store.write(SessionSnapshot(state: SessionState(windows: [WindowState(tabs: [tab], tree: tree)]),
                                        changedContents: [tab.id: "text"], liveContentIDs: [tab.id]))
        XCTAssertEqual(store.load().state.windows.first?.tree, tree)
        let journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.journalURL)) as? [String: Any])
        func load(_ value: Any?) throws -> TreeState? {
            var changed = journal
            var window = (journal["windows"] as! [[String: Any]])[0]
            window["tree"] = value
            changed["windows"] = [window]
            try JSONSerialization.data(withJSONObject: changed).write(to: store.journalURL)
            let loaded = store.load()
            XCTAssertFalse(loaded.recoveredFromCorruption)
            XCTAssertEqual(loaded.contents[tab.id], "text")
            return try XCTUnwrap(loaded.state.windows.first).tree
        }
        XCTAssertNil(try load(nil))
        for wrong in ["x", 5, ["a"], NSNull()] as [Any] { XCTAssertNil(try load(wrong)) }
        // A wrong value costs only itself.
        XCTAssertEqual(try load(["collapsed": false, "width": "wide", "expanded": ["/a"]]), TreeState(collapsed: false, expanded: ["/a"]))
        XCTAssertEqual(try load(["collapsed": 7, "width": -5, "expanded": [1, 2]]), TreeState())
        XCTAssertEqual(try load(["width": 1e300]), TreeState())
        XCTAssertEqual(TreeState(expanded: (0..<600).map { "/\($0)" }).expanded.first, "/100", "the last ones are kept")
    }

    func testUnchangedContentIsKeptAndClosedTabsAreRemoved() throws {
        let store = SessionStore(directory: dir, fullSync: false)
        let a = TabState(untitledNumber: 1, isDirty: true, hasContent: true)
        let b = TabState(untitledNumber: 2, isDirty: true, hasContent: true)
        try store.write(SessionSnapshot(state: SessionState(windows: [WindowState(tabs: [a, b])]),
                                        changedContents: [a.id: "A", b.id: "B"], liveContentIDs: [a.id, b.id]))
        // b is closed; a did not change since the last write.
        try store.write(SessionSnapshot(state: SessionState(windows: [WindowState(tabs: [a])]),
                                        changedContents: [:], liveContentIDs: [a.id]))
        let loaded = store.load()
        XCTAssertEqual(loaded.contents[a.id], "A")
        XCTAssertNil(loaded.contents[b.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.contentURL(for: b.id).path))
    }

    func testOrphanContentIsNotLost() throws {
        // A content file written just before a crash, before the journal mentioned the tab.
        let store = SessionStore(directory: dir, fullSync: false)
        try store.write(SessionSnapshot(state: SessionState(), changedContents: [:], liveContentIDs: []))
        let id = UUID()
        try AtomicFile.write(Data("набранный текст".utf8), to: store.contentURL(for: id), fullSync: false)
        let loaded = store.load()
        XCTAssertEqual(loaded.orphans[id], "набранный текст")
    }

    func testCorruptJournalIsMovedAsideAndContentsSurvive() throws {
        let store = SessionStore(directory: dir, fullSync: false)
        let a = TabState(untitledNumber: 1, isDirty: true, hasContent: true)
        try store.write(SessionSnapshot(state: SessionState(windows: [WindowState(tabs: [a])]),
                                        changedContents: [a.id: "важное"], liveContentIDs: [a.id]))
        try Data("{ not json".utf8).write(to: store.journalURL)
        let loaded = store.load()
        XCTAssertTrue(loaded.recoveredFromCorruption)
        XCTAssertEqual(loaded.orphans[a.id], "важное")
        let aside = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("session.corrupt-") }
        XCTAssertEqual(aside.count, 1)
    }

    func testAtomicWriteLeavesNoTemporaryFiles() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("f.txt")
        for i in 0..<20 { try AtomicFile.write(Data("v\(i)".utf8), to: url) }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "v19")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["f.txt"])
    }

    func testAtomicWritePreservesPermissions() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("script.sh")
        try Data("#!/bin/sh\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        try AtomicFile.write(Data("#!/bin/sh\necho hi\n".utf8), to: url)
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o755)
    }

    /// Saving through a symlink (e.g. ~/.zshrc → ~/dotfiles/zshrc) updates the target and keeps the link.
    func testAtomicWriteThroughSymlinkUpdatesTargetAndKeepsLink() throws {
        let fm = FileManager.default
        let targetDir = dir.appendingPathComponent("dotfiles")
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let target = targetDir.appendingPathComponent("zshrc")
        try Data("old\n".utf8).write(to: target)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        let link = dir.appendingPathComponent(".zshrc")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "dotfiles/zshrc") // relative link

        try AtomicFile.write(Data("new\n".utf8), to: link)

        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), "dotfiles/zshrc", "the link stays a link")
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "new\n", "the target gets the new contents")
        XCTAssertEqual(try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: targetDir.path), ["zshrc"], "no temporary files left")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path).sorted(), [".zshrc", "dotfiles"])
    }

    /// A chain of links (link2 → link → dotfiles/real.txt) is followed to the end; every link stays a link.
    func testAtomicWriteThroughSymlinkChain() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent("dotfiles"), withIntermediateDirectories: true)
        let real = dir.appendingPathComponent("dotfiles/real.txt")
        let link = dir.appendingPathComponent("link.txt")
        let link2 = dir.appendingPathComponent("link2.txt")
        try Data("old".utf8).write(to: real)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: real.path)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "dotfiles/real.txt") // relative
        try fm.createSymbolicLink(atPath: link2.path, withDestinationPath: link.path) // chain

        try AtomicFile.write(Data("new".utf8), to: link)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), "dotfiles/real.txt")
        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), "new")

        try AtomicFile.write(Data("newer".utf8), to: link2)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link2.path), link.path)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), "dotfiles/real.txt")
        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), "newer")
        XCTAssertEqual(try fm.attributesOfItem(atPath: real.path)[.posixPermissions] as? Int, 0o600)
        // The temporary file lives next to the target, and nothing is left behind.
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.appendingPathComponent("dotfiles").path), ["real.txt"])
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: dir.path)), ["dotfiles", "link.txt", "link2.txt"])
    }

    func testAtomicWriteThroughDanglingSymlinkCreatesTarget() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let link = dir.appendingPathComponent("link.txt")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "missing.txt")
        try AtomicFile.write(Data("x".utf8), to: link)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), "missing.txt")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("missing.txt"), encoding: .utf8), "x")
    }

    func testAtomicWriteSymlinkLoopFails() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let a = dir.appendingPathComponent("a"), b = dir.appendingPathComponent("b")
        try fm.createSymbolicLink(atPath: a.path, withDestinationPath: "b")
        try fm.createSymbolicLink(atPath: b.path, withDestinationPath: "a")
        XCTAssertThrowsError(try AtomicFile.write(Data("x".utf8), to: a))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: a.path), "b")
    }

    func testJournalFromOlderBuildWithMissingKeysLoads() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = UUID()
        let json = """
        {"version":1,"windows":[{"tabs":[{"id":"\(id.uuidString)","isDirty":true,"hasContent":true,"encoding":"utf8",
        "hasBOM":false,"lineEnding":"lf","selection":[0,0],"scrollY":0}]}]}
        """
        try Data(json.utf8).write(to: dir.appendingPathComponent("session.json"))
        let loaded = SessionStore(directory: dir).load()
        XCTAssertEqual(loaded.state.windows.first?.tabs.first?.id, id)
        XCTAssertEqual(loaded.state.windows.first?.bottomPanel, PanelState())
    }

    func testSettingsDefaultsAndPartialFile() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("settings.json")
        try Data(#"{"askToSaveOnQuit": true, "fontSize": 15, "unknown": 1}"#.utf8).write(to: url)
        let s = AppSettings.load(from: url)
        XCTAssertTrue(s.askToSaveOnQuit)
        XCTAssertEqual(s.fontSize, 15)
        XCTAssertEqual(s.defaultEncoding, .utf8)
        XCTAssertFalse(AppSettings().askToSaveOnQuit, "⌘Q does not ask by default")
    }

    func testRecentFilesLimitFromSettings() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let settings = dir.appendingPathComponent("settings.json")
        let history = dir.appendingPathComponent("recent.json")
        try Data(#"["/a","/b"]"#.utf8).write(to: history)

        for (value, expected) in [(-1, 0), (0, 0), (1, 1)] {
            let data = Data("{\"recentFilesLimit\":\(value)}".utf8)
            try data.write(to: settings)
            let limit = AppSettings.load(from: settings).recentFilesLimit
            XCTAssertEqual(limit, expected)
            var recent = RecentFiles.load(from: history, limit: limit)
            XCTAssertEqual(recent.paths, expected == 0 ? [] : ["/a"])
            recent.add("/c")
            XCTAssertEqual(recent.paths, expected == 0 ? [] : ["/c"])
            XCTAssertEqual(try Data(contentsOf: settings), data)
        }
    }

    func testRecentFiles() {
        var r = RecentFiles(limit: 3)
        ["/a", "/b", "/c", "/a", "/d"].forEach { r.add($0) }
        XCTAssertEqual(r.paths, ["/d", "/a", "/c"])
    }
}

/// Plugin panels in the session.
final class PanelSessionTests: XCTestCase {
    func testOldAndDamagedRecordsKeepTheSession() throws {
        let tab = { (plugins: String) in Data("""
        {"version": 1, "windows": [{"tabs": [{"id": "\(UUID().uuidString)", "isDirty": true, "hasContent": true, "encoding": "utf-8",
          "hasBOM": false, "lineEnding": "lf", "selection": [0, 0], "scrollY": 0, "plugins": \(plugins)}]}]}
        """.utf8) }
        let encoding = TextEncoding.utf8.rawValue, ending = LineEnding.lf.rawValue
        func decode(_ plugins: String) throws -> TabPluginState? {
            let json = String(decoding: tab(plugins), as: UTF8.self)
                .replacingOccurrences(of: "\"utf-8\"", with: "\"\(encoding)\"").replacingOccurrences(of: "\"lf\"", with: "\"\(ending)\"")
            return try JSONDecoder().decode(SessionState.self, from: Data(json.utf8)).windows[0].tabs[0].plugins?["p"]
        }
        // Written before panels existed.
        XCTAssertEqual(try decode(#"{"p": {"attached": true, "docState": "QQ=="}}"#), TabPluginState(attached: true, docState: "QQ=="))
        // A record from another version of znotes: the panel is forgotten, the rest stays.
        XCTAssertEqual(try decode(#"{"p": {"attached": true, "panels": [{"id": 5}]}}"#), TabPluginState(attached: true))
        let panel = TabPanelState(id: "side", kind: "side", edge: "left", visible: true, size: 250)
        let state = TabPluginState(panels: [panel])
        XCTAssertFalse(state.isEmpty)
        XCTAssertEqual(try JSONDecoder().decode(TabPluginState.self, from: JSONEncoder().encode(state)), state)
    }
}

/// Line endings in the session: `.text` files keep them, `.txt` files of older versions are upgraded.
final class LineEndingSessionTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-endings-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private struct Interrupted: Error {}
    private let mixed = "a\r\nb\nc\rd\r\r\n"

    private func store(_ preserves: Bool = true) -> SessionStore {
        SessionStore(directory: dir, fullSync: false, preservesLineEndings: preserves)
    }

    private func snapshot(_ tabs: [TabState], changed: [UUID: String] = [:]) -> SessionSnapshot {
        SessionSnapshot(state: SessionState(windows: [WindowState(tabs: tabs)]), changedContents: changed,
                        liveContentIDs: Set(tabs.map { $0.id }))
    }

    private func bytes(_ text: String?) -> [UInt8]? { text.map { Array($0.utf8) } }

    private func files() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("tabs").path))
    }

    func testContentsKeepEveryBreak() throws {
        for text in ["a\nb\n", "a\rb\r", "a\r\nb\r\n", mixed] {
            let tab = TabState(untitledNumber: 1, hasContent: true, lineEnding: .cr, lineEndingChosen: true, rawOffsets: true)
            try store().write(snapshot([tab], changed: [tab.id: text]))
            let loaded = store().load()
            XCTAssertEqual(bytes(loaded.contents[tab.id]), bytes(text))
            XCTAssertEqual(loaded.state.windows[0].tabs[0], tab)
            XCTAssertEqual(try Data(contentsOf: store().contentURL(for: tab.id)), Data(text.utf8))
            XCTAssertEqual(try files(), ["\(tab.id.uuidString).text"])
        }
    }

    /// The format of the versions before `.text`: tests play such a version with it.
    func testSwitchedOffStoreWritesTheOldFormat() throws {
        let tab = TabState(untitledNumber: 1, hasContent: true, lineEnding: .crlf)
        let old = SessionStore(directory: dir, fullSync: false)
        XCTAssertFalse(old.preservesLineEndings)
        try old.write(snapshot([tab], changed: [tab.id: "a\nb"]))
        XCTAssertEqual(try files(), ["\(tab.id.uuidString).txt"])
        let journal = try String(contentsOf: old.journalURL, encoding: .utf8)
        XCTAssertFalse(journal.contains("rawOffsets"))
        XCTAssertFalse(journal.contains("lineEndingChosen"))
        XCTAssertEqual(bytes(old.load().contents[tab.id]), bytes("a\nb"))
    }

    func testOldSessionIsUpgradedWithoutLoss() throws {
        let kinds = LineEnding.allCases
        let tabs = kinds.map { TabState(untitledNumber: 1, hasContent: true, lineEnding: $0, selection: [2, 3]) }
        try store(false).write(snapshot(tabs, changed: Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, "a\nbb\nc") })))

        let loaded = store().load()
        for (tab, ending) in zip(tabs, kinds) {
            // The bytes the older version would have saved into a file.
            XCTAssertEqual(loaded.contents[tab.id].map { Data($0.utf8) },
                           try TextCodec.encode("a\nbb\nc", encoding: .utf8, hasBOM: false, lineEnding: ending))
        }
        XCTAssertEqual(loaded.state.windows[0].tabs.map { $0.selection }, [[2, 3], [3, 4], [2, 3]])
        XCTAssertEqual(loaded.state.windows[0].tabs.map { $0.rawOffsets }, [true, true, true])
        XCTAssertEqual(try files(), Set(tabs.map { "\($0.id.uuidString).txt" }), "loading changes nothing on disk")

        // Nothing was typed, and the user picks another kind for new lines: the text stays.
        var state = loaded.state
        for i in state.windows[0].tabs.indices { state.windows[0].tabs[i].lineEnding = .cr }
        try store().write(SessionSnapshot(state: state, changedContents: [:], liveContentIDs: Set(tabs.map { $0.id })))
        XCTAssertEqual(try files(), Set(tabs.map { "\($0.id.uuidString).text" }))
        let again = store().load()
        XCTAssertEqual(again.contents, loaded.contents)
        XCTAssertEqual(again.state.windows[0].tabs.map { $0.selection }, [[2, 3], [3, 4], [2, 3]], "moved only once")
    }

    /// The editor of an older version could hold a CR in any tab; saving turned it into the tab's line ending.
    func testOldSessionWithStrayBreaksIsUpgradedAsItWouldBeSaved() throws {
        let text = "x\r\ny\rz\na"
        let tabs = LineEnding.allCases.map { TabState(untitledNumber: 1, hasContent: true, lineEnding: $0) }
        try store(false).write(snapshot(tabs, changed: Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, text) })))
        let saved = try LineEnding.allCases.map {
            try TextCodec.encode(text, encoding: .utf8, hasBOM: false, lineEnding: $0)
        }

        let loaded = store().load()
        XCTAssertEqual(tabs.map { loaded.contents[$0.id].map { Data($0.utf8) } }, saved)
        try store().write(SessionSnapshot(state: loaded.state, changedContents: [:], liveContentIDs: Set(tabs.map { $0.id })))
        XCTAssertEqual(try tabs.map { try Data(contentsOf: store().contentURL(for: $0.id)) }, saved)
    }

    /// With the journal unreadable there is no line ending to apply: the disk keeps what `load()` gave out.
    func testUpgradeAfterCorruptJournalKeepsTheLoadedText() throws {
        let tab = TabState(untitledNumber: 1, hasContent: true, lineEnding: .crlf)
        try store(false).write(snapshot([tab], changed: [tab.id: "a\nb"]))
        try Data("{ not json".utf8).write(to: store().journalURL)

        let loaded = store().load()
        XCTAssertEqual(bytes(loaded.orphans[tab.id]), bytes("a\nb"))
        try store().write(snapshot([tab]))
        XCTAssertEqual(bytes(store().load().contents[tab.id]), bytes("a\nb"))
    }

    func testCleanTabKeepsItsOldSelection() throws {
        let tab = TabState(filePath: "/tmp/a.txt", lineEnding: .crlf, selection: [5, 1])
        try store(false).write(SessionSnapshot(state: SessionState(windows: [WindowState(tabs: [tab])]),
                                               changedContents: [:], liveContentIDs: []))
        XCTAssertEqual(store().load().state.windows[0].tabs[0], tab, "there is no text to count breaks in")
    }

    func testOrphansOfBothFormats() throws {
        try store().write(snapshot([]))
        let new = UUID(), old = UUID()
        try AtomicFile.write(Data(mixed.utf8), to: store().contentURL(for: new), fullSync: false)
        try AtomicFile.write(Data("a\nb".utf8), to: store(false).contentURL(for: old), fullSync: false)
        let loaded = store().load()
        XCTAssertEqual(bytes(loaded.orphans[new]), bytes(mixed))
        XCTAssertEqual(bytes(loaded.orphans[old]), bytes("a\nb"))
    }

    /// Stops the write after every change on disk in turn, and checks what a restart finds.
    private func interrupt(_ prepare: () throws -> Void, _ next: SessionSnapshot,
                           check: (LoadedSession, Int) throws -> Void) throws -> Int {
        var steps = 0
        while true {
            try? FileManager.default.removeItem(at: dir)
            try prepare()
            let writer = store()
            var done = 0
            writer.didChangeDisk = {
                done += 1
                if done > steps { throw Interrupted() }
            }
            // `steps` changes are made, then the process dies.
            var finished = true
            do { try writer.write(next) } catch is Interrupted { finished = false }
            try check(store().load(), steps + 1)
            if finished { return steps }
            steps += 1
        }
    }

    func testInterruptedWriteOfNewSessionKeepsBreaks() throws {
        var tab = TabState(untitledNumber: 1, hasContent: true, lineEnding: .crlf, rawOffsets: true)
        let before = "a\r\nb", after = "a\r\nb\rc\n"
        let first = snapshot([tab], changed: [tab.id: before])
        tab.lineEnding = .cr // the journal changes together with the text
        let steps = try interrupt({ try self.store().write(first) }, snapshot([tab], changed: [tab.id: after])) { loaded, step in
            XCTAssertEqual(bytes(loaded.contents[tab.id]), bytes(after), "stopped after change \(step)")
        }
        XCTAssertEqual(steps, 2, "content, journal")
    }

    /// A `.txt` session: the upgrade writes `.text`, the journal, then removes `.txt`.
    func testInterruptedUpgradeKeepsBreaks() throws {
        var typed = TabState(untitledNumber: 1, hasContent: true, lineEnding: .crlf)
        var untouched = TabState(untitledNumber: 2, hasContent: true, lineEnding: .crlf)
        let first = snapshot([typed, untouched], changed: [typed.id: "a\nb", untouched.id: "c\nd"])
        for tab in [typed, untouched] { XCTAssertEqual(tab.rawOffsets, nil) }
        typed.lineEnding = .cr
        untouched.lineEnding = .cr
        typed.rawOffsets = true
        untouched.rawOffsets = true
        let next = snapshot([typed, untouched], changed: [typed.id: "a\r\nb\rc"])

        var seen: [[String]] = []
        let steps = try interrupt({ try self.store(false).write(first) }, next) { loaded, step in
            XCTAssertEqual(bytes(loaded.contents[untouched.id]), bytes("c\r\nd"), "stopped after change \(step)")
            XCTAssertEqual(bytes(loaded.contents[typed.id]), bytes("a\r\nb\rc"), "stopped after change \(step)")
            seen.append(try files().map { String($0.split(separator: ".")[1]) }.sorted())
        }
        XCTAssertEqual(steps, 5, "two contents, journal, two removals")
        XCTAssertEqual(seen.first, ["text", "txt", "txt"])
        XCTAssertEqual(seen.last, ["text", "text"])
    }

    private func age(_ store: SessionStore, _ id: UUID, by seconds: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -seconds)],
                                              ofItemAtPath: store.contentURL(for: id).path)
    }

    /// New version, the older one (typed in the same tab), the new one again.
    func testTextTypedInTheOlderVersionIsKept() throws {
        var tab = TabState(filePath: "/tmp/a", isDirty: true, hasContent: true, lineEnding: .crlf, rawOffsets: true)
        try store().write(snapshot([tab], changed: [tab.id: mixed]))
        try age(store(), tab.id, by: 60)
        tab.rawOffsets = nil
        tab.selection = [2, 1]
        try store(false).write(snapshot([tab], changed: [tab.id: "a\nb"]))

        let loaded = store().load()
        XCTAssertEqual(bytes(loaded.contents[tab.id]), bytes("a\r\nb"))
        XCTAssertEqual(loaded.state.windows[0].tabs[0].selection, [3, 1])
        XCTAssertEqual(loaded.orphans.values.map { bytes($0) }, [bytes(mixed)])
        let other = try XCTUnwrap(loaded.orphans.keys.first)
        XCTAssertNotEqual(other, tab.id)

        // Killed before the first write, and after it.
        XCTAssertEqual(store().load().orphans, loaded.orphans)
        let extra = TabState(id: other, untitledNumber: 1, hasContent: true, rawOffsets: true)
        try store().write(snapshot(loaded.state.windows[0].tabs + [extra]))
        let again = store().load()
        XCTAssertEqual(again.contents, [tab.id: "a\r\nb", other: mixed])
        XCTAssertEqual(again.orphans, [:])
    }

    /// The older version was killed after its `.txt`, before its journal: the tab still belongs to `.text`.
    func testOlderVersionKilledBeforeItsJournal() throws {
        let tab = TabState(untitledNumber: 1, hasContent: true, lineEnding: .crlf, rawOffsets: true)
        try store().write(snapshot([tab], changed: [tab.id: mixed]))
        try age(store(), tab.id, by: 60)
        try AtomicFile.write(Data("a\nb".utf8), to: store(false).contentURL(for: tab.id), fullSync: false)
        let loaded = store().load()
        XCTAssertEqual(loaded.contents, [tab.id: mixed])
        XCTAssertEqual(loaded.orphans.values.map { bytes($0) }, [bytes("a\r\nb")])
        XCTAssertNil(loaded.orphans[tab.id])
    }

    /// The older version re-read the file and made the tab clean: the unsaved text must not take the id of that tab.
    func testUnsavedTextOfACleanTabGetsItsOwnID() throws {
        var tab = TabState(filePath: "/tmp/a", isDirty: true, hasContent: true, rawOffsets: true)
        try store().write(snapshot([tab], changed: [tab.id: mixed]))
        tab.isDirty = false
        tab.hasContent = false
        tab.rawOffsets = nil
        try store(false).write(SessionSnapshot(state: SessionState(windows: [WindowState(tabs: [tab])]),
                                               changedContents: [:], liveContentIDs: []))
        let loaded = store().load()
        XCTAssertEqual(loaded.contents, [:])
        XCTAssertEqual(loaded.orphans.values.map { bytes($0) }, [bytes(mixed)])
        XCTAssertNil(loaded.orphans[tab.id])
        XCTAssertEqual(store().load().orphans, loaded.orphans)
    }

    /// Every state after new → old → new: whatever is killed while the texts are separated, both texts come back once.
    func testInterruptedSeparationKeepsBothTextsOnce() throws {
        let tab = TabState(untitledNumber: 1, hasContent: true, lineEnding: .crlf)
        for journal in [true, false] {
            for step in 0..<3 {
                try? FileManager.default.removeItem(at: dir)
                var new = tab
                new.rawOffsets = true
                try store().write(snapshot([new], changed: [tab.id: mixed]))
                try age(store(), tab.id, by: 60)
                if journal {
                    try store(false).write(snapshot([tab], changed: [tab.id: "a\nb"]))
                } else {
                    try AtomicFile.write(Data("a\nb".utf8), to: store(false).contentURL(for: tab.id), fullSync: false)
                }
                let (own, other) = journal ? ("a\r\nb", mixed) : (mixed, "a\r\nb")
                let killed = store()
                var done = 0
                killed.didChangeDisk = {
                    done += 1
                    if done > step { throw Interrupted() }
                }
                let cut = killed.load()
                XCTAssertEqual(bytes(cut.contents[tab.id]), bytes(own), "the running app has it even when the disk is full")
                XCTAssertEqual(cut.orphans.values.map { bytes($0) }, [bytes(other)])
                XCTAssertEqual(cut.unwritten.isEmpty, step == 2, "step \(step)")

                for start in 1...3 {
                    let loaded = store().load(), note = "journal \(journal), step \(step), start \(start)"
                    XCTAssertEqual(bytes(loaded.contents[tab.id]), bytes(own), note)
                    XCTAssertEqual(loaded.orphans.values.map { bytes($0) }, [bytes(other)], note)
                    XCTAssertNil(loaded.orphans[tab.id], note)
                    XCTAssertEqual(loaded.unwritten, [], note)
                }
            }
        }
    }
}
