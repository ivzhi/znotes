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

/// IVZH-63: plugin panels in the session.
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
