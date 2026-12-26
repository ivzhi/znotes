import XCTest
@testable import ZNotesCore

final class ShellResolverTests: XCTestCase {
    func testEtcShellsKeepsOnlyExecutablesAndSkipsCommentsAndBlanks() {
        let text = """
        # List of acceptable shells for chpass(1).
        # Ftp daemons will not serve users with non-listed shells.

        /bin/bash
        /bin/csh
          /bin/zsh
        /bin/does-not-exist
        relative/sh
        /bin/zsh
        """
        let ok: Set<String> = ["/bin/bash", "/bin/csh", "/bin/zsh"]
        XCTAssertEqual(ShellResolver.parseEtcShells(text, isExecutable: { ok.contains($0) }), ["/bin/bash", "/bin/csh", "/bin/zsh"])
    }

    func testDefaultIsPasswdShell() throws {
        let launch = try ShellResolver.resolve(settings: TerminalSettings(), userShell: "/bin/zsh", isExecutable: { _ in true })
        XCTAssertEqual(launch.executable, "/bin/zsh")
        XCTAssertEqual(ShellResolver.userShell(accountShell: "/opt/homebrew/bin/fish"), "/opt/homebrew/bin/fish")
        XCTAssertEqual(ShellResolver.userShell(accountShell: nil), "/bin/zsh")
    }

    func testSettingsShellWinsAndEmptyArgsMeanLoginShell() throws {
        var s = TerminalSettings()
        s.shell = "/bin/bash"
        let l = try ShellResolver.resolve(settings: s, userShell: "/bin/zsh", isExecutable: { _ in true })
        XCTAssertEqual(l.executable, "/bin/bash")
        XCTAssertEqual(l.execName, "-bash")
        XCTAssertTrue(l.isLogin)
        XCTAssertEqual(l.args, [])
    }

    func testExplicitArgsStartNonLoginShell() throws {
        var s = TerminalSettings()
        s.shell = "/bin/bash"
        s.shellArgs = ["--norc", "-i"]
        let l = try ShellResolver.resolve(settings: s, userShell: "/bin/zsh", isExecutable: { _ in true })
        XCTAssertEqual(l.args, ["--norc", "-i"])
        XCTAssertEqual(l.execName, "bash")
        XCTAssertFalse(l.isLogin)
    }

    func testNotExecutableIsAnErrorNotACrash() {
        var s = TerminalSettings()
        s.shell = "/nonexistent/shell"
        XCTAssertThrowsError(try ShellResolver.resolve(settings: s, userShell: "/bin/zsh", isExecutable: { _ in false })) {
            XCTAssertEqual($0 as? ShellError, .notExecutable("/nonexistent/shell"))
        }
    }
}

final class ShellEnvironmentTests: XCTestCase {
    private func env(_ parent: [String: String] = [:], overrides: [String: String] = [:]) -> [String: String] {
        let list = ShellEnvironment.build(parent: parent, shellPath: "/bin/zsh", localeIdentifier: "ru_RU", appVersion: "1.2", overrides: overrides)
        return Dictionary(uniqueKeysWithValues: list.map { e in
            let i = e.firstIndex(of: "=")!
            return (String(e[..<i]), String(e[e.index(after: i)...]))
        })
    }

    func testTerminalIdentity() {
        let e = env()
        XCTAssertEqual(e["TERM"], "xterm-256color")
        XCTAssertEqual(e["COLORTERM"], "truecolor")
        XCTAssertEqual(e["TERM_PROGRAM"], "znotes")
        XCTAssertEqual(e["TERM_PROGRAM_VERSION"], "1.2")
        XCTAssertEqual(e["LANG"], "ru_RU.UTF-8")
        XCTAssertTrue(e["LANG"]!.hasSuffix(".UTF-8"))
    }

    func testShellIsAlwaysTheResolvedShell() {
        XCTAssertEqual(env(["SHELL": "/bin/fish"])["SHELL"], "/bin/zsh")
    }

    func testAppVariablesDoNotLeak() {
        let e = env(["ZNOTES_SUPPORT_DIR": "/x", "ZNOTES_TEST_SCRIPT": "/y", "SECRET_TOKEN": "t", "HOME": "/Users/u", "USER": "u", "SSH_AUTH_SOCK": "/s"])
        XCTAssertNil(e["ZNOTES_SUPPORT_DIR"])
        XCTAssertNil(e["ZNOTES_TEST_SCRIPT"])
        XCTAssertNil(e["SECRET_TOKEN"])
        XCTAssertEqual(e["HOME"], "/Users/u")
        XCTAssertEqual(e["SSH_AUTH_SOCK"], "/s")
    }

    func testSettingsEnvOverridesBase() {
        let e = env(overrides: ["TERM": "vt100", "EDITOR": "vim"])
        XCTAssertEqual(e["TERM"], "vt100")
        XCTAssertEqual(e["EDITOR"], "vim")
    }

    func testLangFallback() {
        let all: (String) -> Bool = { _ in true }
        XCTAssertEqual(ShellEnvironment.lang(forLocaleIdentifier: "C", localeExists: all), "en_US.UTF-8")
        XCTAssertEqual(ShellEnvironment.lang(forLocaleIdentifier: "en-GB", localeExists: all), "en_GB.UTF-8")
        XCTAssertEqual(ShellEnvironment.lang(forLocaleIdentifier: "de_DE@calendar=gregorian", localeExists: all), "de_DE.UTF-8")
    }

    func testNonexistentRegionFallsBackToMainRegionOfTheLanguage() {
        let existing: Set<String> = ["ru_RU.UTF-8", "en_US.UTF-8", "en_GB.UTF-8"]
        let has: (String) -> Bool = { existing.contains($0) }
        XCTAssertEqual(ShellEnvironment.lang(forLocaleIdentifier: "ru_ES", localeExists: has), "ru_RU.UTF-8")
        XCTAssertEqual(ShellEnvironment.lang(forLocaleIdentifier: "en_RU", localeExists: has), "en_US.UTF-8")
        XCTAssertEqual(ShellEnvironment.lang(forLocaleIdentifier: "ru_RU", localeExists: has), "ru_RU.UTF-8")
        XCTAssertEqual(ShellEnvironment.lang(forLocaleIdentifier: "xx_YY", localeExists: has), "en_US.UTF-8")
        XCTAssertEqual(ShellEnvironment.lang(forLocaleIdentifier: "ru_ES", localeExists: { _ in false }), "en_US.UTF-8")
    }

    func testSystemHasTheDefaultLocale() {
        XCTAssertTrue(ShellEnvironment.systemLocaleExists("en_US.UTF-8"))
    }
}

final class KeyRouteTests: XCTestCase {
    private func r(_ code: UInt16, _ m: KeyModifiers, terminal: Bool) -> KeyRoute.Route {
        KeyRoute.route(keyCode: code, modifiers: m, focusInTerminal: terminal)
    }

    func testGraveTogglesEverywhereIncludingISOKeyCode() {
        for code: UInt16 in [50, 10] {
            for t in [false, true] {
                XCTAssertEqual(r(code, [.control], terminal: t), .togglePanel, "code \(code) terminal \(t)")
                XCTAssertEqual(r(code, [.control, .shift], terminal: t), .newConsoleTab)
            }
        }
        XCTAssertEqual(r(50, [], terminal: false), .passThrough)
        XCTAssertEqual(r(50, [.command], terminal: false), .passThrough)
    }

    func testEditorKeepsScaffoldBehavior() {
        XCTAssertEqual(r(48, [.control], terminal: false), .nextDocumentTab)
        XCTAssertEqual(r(48, [.control, .shift], terminal: false), .previousDocumentTab)
        XCTAssertEqual(r(109, [], terminal: false), .openMenu(0))
        XCTAssertEqual(r(109, [.function], terminal: false), .openMenu(0))
        XCTAssertEqual(r(109, [.shift], terminal: false), .passThrough)
        for (code, idx) in [(3, 0), (14, 1), (1, 2), (9, 3), (35, 4), (4, 5)] {
            XCTAssertEqual(r(UInt16(code), [.control, .option], terminal: false), .openMenu(idx))
        }
        XCTAssertEqual(r(3, [.control, .option, .command], terminal: false), .passThrough)
    }

    func testTerminalGetsEverythingExceptCommandAndToggleKeys() {
        XCTAssertEqual(r(109, [], terminal: true), .passThrough, "F10 goes to htop/mc")
        XCTAssertEqual(r(48, [.control], terminal: true), .passThrough, "⌃Tab goes to mc")
        XCTAssertEqual(r(48, [.control, .shift], terminal: true), .passThrough)
        XCTAssertEqual(r(3, [.control, .option], terminal: true), .passThrough)
        XCTAssertEqual(r(15, [.control], terminal: true), .passThrough, "⌃R is history search in zsh")
    }

    func testCommandWClosesConsoleTabOnlyInTerminal() {
        XCTAssertEqual(r(13, [.command], terminal: true), .closeConsoleTab)
        XCTAssertEqual(r(13, [.command], terminal: false), .passThrough)
        XCTAssertEqual(r(13, [.command, .shift], terminal: true), .passThrough, "⌘⇧W still closes the window")
    }

    func testMenuEquivalentsInTerminalNeedCommand() {
        XCTAssertTrue(KeyRoute.menuMayHandleEquivalent(keyCode: 0, modifiers: [.command], focusInTerminal: true))
        XCTAssertTrue(KeyRoute.menuMayHandleEquivalent(keyCode: 0, modifiers: [.command, .shift], focusInTerminal: true))
        XCTAssertFalse(KeyRoute.menuMayHandleEquivalent(keyCode: 0, modifiers: [.control], focusInTerminal: true), "⌃Tab and plugin ⌃-shortcuts")
        XCTAssertFalse(KeyRoute.menuMayHandleEquivalent(keyCode: 0, modifiers: [], focusInTerminal: true))
        XCTAssertTrue(KeyRoute.menuMayHandleEquivalent(keyCode: 0, modifiers: [.control], focusInTerminal: false))
    }
}

final class TerminalSettingsTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-ts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testDefaultsWhenSectionMissingOrWrongType() {
        XCTAssertEqual(TerminalSettings(json: nil), TerminalSettings())
        XCTAssertEqual(TerminalSettings(json: "text"), TerminalSettings())
        XCTAssertEqual(TerminalSettings(json: [1, 2]), TerminalSettings())
        let d = TerminalSettings()
        XCTAssertNil(d.shell)
        XCTAssertEqual(d.scrollbackLines, 5000)
        XCTAssertFalse(d.optionAsMeta)
        XCTAssertFalse(d.allowClipboardWrite)
    }

    func testClipboardWriteKey() {
        XCTAssertFalse(TerminalSettings(json: ["allowClipboardWrite": "yes"]).allowClipboardWrite)
        let on = TerminalSettings(json: ["allowClipboardWrite": true])
        XCTAssertTrue(on.allowClipboardWrite)
        XCTAssertEqual(TerminalSettings(json: on.json), on)
    }

    func testWrongTypeOfOneKeyOnlyResetsThatKey() {
        let t = TerminalSettings(json: ["shell": 5, "scrollbackLines": "many", "optionAsMeta": true, "env": ["A": "1", "B": 2],
                                        "shellArgs": ["-l"], "externalTerminal": "com.googlecode.iterm2"])
        XCTAssertNil(t.shell)
        XCTAssertEqual(t.scrollbackLines, 5000)
        XCTAssertTrue(t.optionAsMeta)
        XCTAssertEqual(t.env, ["A": "1"])
        XCTAssertEqual(t.shellArgs, ["-l"])
        XCTAssertEqual(t.externalTerminal, "com.googlecode.iterm2")
    }

    func testAppSettingsDecodesAndEncodesTerminalSection() throws {
        let json = #"{"theme":"dark","terminal":{"shell":"/bin/bash","env":{"X":"1"}}}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        XCTAssertEqual(s.terminal.shell, "/bin/bash")
        XCTAssertEqual(s.terminal.env, ["X": "1"])
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(again.terminal, s.terminal)
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).terminal, TerminalSettings())
    }

    func testMergeWriteChangesOnlyTheSectionAndKeepsUnknownKeys() throws {
        let url = dir.appendingPathComponent("settings.json")
        try Data(#"{"theme":"dark","futureKey":{"a":[1,2,3]},"terminal":{"shell":"/bin/zsh","unknownTerminalKey":true}}"#.utf8).write(to: url)
        try SettingsStore(url: url).change([(["terminal", "shell"], .string("/bin/bash"))])
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(root["theme"] as? String, "dark")
        XCTAssertEqual((root["futureKey"] as? [String: Any])?["a"] as? [Int], [1, 2, 3])
        let term = try XCTUnwrap(root["terminal"] as? [String: Any])
        XCTAssertEqual(term["shell"] as? String, "/bin/bash")
        XCTAssertEqual(term["unknownTerminalKey"] as? Bool, true)
        try SettingsStore(url: url).change([(["plugins"], JSONValue(any: ["enabled": ["a"]]))])
        let root2 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual((root2["terminal"] as? [String: Any])?["shell"] as? String, "/bin/bash", "another section is untouched")
        XCTAssertNotNil(root2["plugins"])
    }

    func testNilValueWritesNullAndMeansDefault() throws {
        let url = dir.appendingPathComponent("settings.json")
        try SettingsStore(url: url).change([(["terminal", "shell"], .string("/bin/bash"))])
        try SettingsStore(url: url).change([(["terminal", "shell"], .null)])
        XCTAssertNil(TerminalSettings.load(from: url).shell)
    }

    func testUnreadableExistingFileIsNotReplaced() throws {
        let url = dir.appendingPathComponent("settings.json")
        let content = Data(#"{"theme":"dark"}"#.utf8)
        try content.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        if getuid() != 0 {
            XCTAssertThrowsError(try SettingsStore(url: url).change([(["terminal", "shell"], .string("/bin/bash"))]))
            XCTAssertThrowsError(try SettingsStore(url: url).change([(["terminal"], .object([:]))]))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), content)
    }

    func testUnparsableFileIsLeftByteForByte() throws {
        let url = dir.appendingPathComponent("settings.json")
        let broken = Data(#"{"theme": "dark", oops"#.utf8)
        try broken.write(to: url)
        XCTAssertThrowsError(try SettingsStore(url: url).change([(["terminal", "shell"], .string("/bin/bash"))])) {
            guard case SettingsFile.UpdateError.notParsable = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try SettingsStore(url: url).change([(["terminal"], .object([:]))]))
        XCTAssertEqual(try Data(contentsOf: url), broken)
    }

    func testWriteIsAtomicAndLeavesNoTemporaryFile() throws {
        let url = dir.appendingPathComponent("settings.json")
        try SettingsStore(url: url).change([(["terminal", "optionAsMeta"], .bool(true))])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["settings.json"])
        XCTAssertTrue(TerminalSettings.load(from: url).optionAsMeta)
    }
}

final class ExternalTerminalsTests: XCTestCase {
    final class FakeHost: ExternalTerminalHost {
        var installed: [String: URL] = [:]
        var opened: [(URL, URL)] = []
        var ran: [(URL, [String])] = []
        func applicationURL(bundleID: String) -> URL? { installed[bundleID] }
        func openFolder(_ folder: URL, withApplicationAt app: URL) throws { opened.append((folder, app)) }
        func run(executable: URL, arguments: [String]) throws { ran.append((executable, arguments)) }
    }

    let folder = URL(fileURLWithPath: "/tmp/my dir", isDirectory: true)

    func testRegistryContainsTheDocumentedTerminals() {
        let ids = Set(ExternalTerminals.all.map { $0.bundleID })
        XCTAssertTrue(ids.isSuperset(of: ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
                                           "com.github.wez.wezterm", "net.kovidgoyal.kitty", "org.alacritty", "dev.warp.Warp-Stable"]))
    }

    func testTerminalAndITermOpenTheFolderWithTheApp() throws {
        let host = FakeHost()
        host.installed = ["com.apple.Terminal": URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                          "com.googlecode.iterm2": URL(fileURLWithPath: "/Applications/iTerm.app")]
        try ExternalTerminals.open(folder: folder, bundleID: nil, host: host)
        try ExternalTerminals.open(folder: folder, bundleID: "com.googlecode.iterm2", host: host)
        XCTAssertEqual(host.opened.map { $0.1.lastPathComponent }, ["Terminal.app", "iTerm.app"])
        XCTAssertEqual(host.opened.map { $0.0 }, [folder, folder])
        XCTAssertTrue(host.ran.isEmpty)
    }

    func testCLITerminalsGetTheirDirectoryFlag() throws {
        let host = FakeHost()
        host.installed = ["com.github.wez.wezterm": URL(fileURLWithPath: "/Applications/WezTerm.app"),
                          "net.kovidgoyal.kitty": URL(fileURLWithPath: "/Applications/kitty.app"),
                          "org.alacritty": URL(fileURLWithPath: "/Applications/Alacritty.app")]
        for id in ["com.github.wez.wezterm", "net.kovidgoyal.kitty", "org.alacritty"] {
            try ExternalTerminals.open(folder: folder, bundleID: id, host: host)
        }
        XCTAssertEqual(host.ran.map { $0.1 }, [["start", "--cwd", "/tmp/my dir"], ["--directory", "/tmp/my dir"], ["--working-directory", "/tmp/my dir"]])
        XCTAssertTrue(host.ran[0].0.path.hasSuffix("WezTerm.app/Contents/MacOS/wezterm-gui"))
        XCTAssertTrue(host.opened.isEmpty)
    }

    func testNotInstalledAndUnknown() {
        let host = FakeHost()
        XCTAssertThrowsError(try ExternalTerminals.open(folder: folder, bundleID: "com.googlecode.iterm2", host: host)) {
            XCTAssertEqual($0 as? ExternalTerminalError, .notInstalled(name: "iTerm2"))
        }
        XCTAssertThrowsError(try ExternalTerminals.open(folder: folder, bundleID: "x.y", host: host)) {
            XCTAssertEqual($0 as? ExternalTerminalError, .unknown(bundleID: "x.y"))
        }
        XCTAssertTrue(host.opened.isEmpty && host.ran.isEmpty)
        host.installed["com.apple.Terminal"] = URL(fileURLWithPath: "/T.app")
        XCTAssertEqual(ExternalTerminals.installed(host: host).map { $0.name }, ["Terminal"])
    }
}

final class ConsoleStateTests: XCTestCase {
    func testResolveCwd() {
        XCTAssertEqual(ConsoleState.resolveCwd("/exists", fileExists: { $0 == "/exists" }, home: "/home/u"), "/exists")
        XCTAssertEqual(ConsoleState.resolveCwd("/gone", fileExists: { _ in false }, home: "/home/u"), "/home/u")
        XCTAssertEqual(ConsoleState.resolveCwd("", fileExists: { _ in true }, home: "/home/u"), "/home/u")
    }

    func testSessionWithoutConsoleFieldDecodesAndConsoleRoundTrips() throws {
        let old = #"{"version":1,"windows":[{"tabs":[],"activeTabIndex":0,"bottomPanel":{"collapsed":false,"size":300},"sidePanel":{"collapsed":true,"size":220}}]}"#
        let s = try JSONDecoder().decode(SessionState.self, from: Data(old.utf8))
        XCTAssertNil(s.windows[0].console)
        XCTAssertEqual(s.windows[0].bottomPanel, PanelState(collapsed: false, size: 300))

        var w = WindowState(tabs: [], bottomPanel: PanelState(collapsed: false, size: 300))
        w.console = ConsoleState(tabs: [ConsoleTabState(cwd: "/a"), ConsoleTabState(cwd: "/b c")], activeIndex: 1)
        let back = try JSONDecoder().decode(SessionState.self, from: JSONEncoder().encode(SessionState(windows: [w])))
        XCTAssertEqual(back.windows[0].console, w.console)
        XCTAssertEqual(back.windows[0].bottomPanel.size, 300)
    }
}

final class ToolbarSettingKeyTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-toolbar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testShowToolbarDefaultsToTrueAndReadsFromFile() throws {
        XCTAssertTrue(AppSettings().showToolbar)
        XCTAssertTrue(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).showToolbar)
        XCTAssertFalse(try JSONDecoder().decode(AppSettings.self, from: Data(#"{"showToolbar":false}"#.utf8)).showToolbar)
    }

    func testChangingOneKeyKeepsForeignKeys() throws {
        let url = dir.appendingPathComponent("settings.json")
        try Data(#"{"theme":"dark","futureKey":{"a":[1,2]},"showToolbar":true}"#.utf8).write(to: url)
        try SettingsStore(url: url).change([(["showToolbar"], .bool(false))])
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(root["showToolbar"] as? Bool, false)
        XCTAssertEqual(root["theme"] as? String, "dark")
        XCTAssertEqual((root["futureKey"] as? [String: Any])?["a"] as? [Int], [1, 2])
    }

    func testBrokenFileIsLeftUnchanged() throws {
        let url = dir.appendingPathComponent("settings.json")
        let broken = Data(#"{"theme": "dark", "oops"#.utf8)
        try broken.write(to: url)
        XCTAssertThrowsError(try SettingsStore(url: url).change([(["showToolbar"], .bool(false))]))
        XCTAssertEqual(try Data(contentsOf: url), broken)
    }
}

final class TerminalLinesTests: XCTestCase {
    func testArguments() {
        let parse = TerminalSettings.arguments(fromLines:)
        XCTAssertEqual(parse(""), [])
        XCTAssertEqual(parse("-c\n echo  a \n\n"), ["-c", " echo  a "])
        XCTAssertEqual(parse("-c\n\nx"), ["-c", "", "x"])
        XCTAssertEqual(parse("-c\r\nx\r\n"), ["-c", "x"], "text pasted from Windows")
    }

    func testEnvironment() throws {
        XCTAssertEqual(try TerminalSettings.environment(fromLines: "B=2\r\n\r\nA=x=y"), ["A": "x=y", "B": "2"])
        XCTAssertEqual(TerminalSettings.lines(of: ["B": "2", "A": "1"]), "A=1\nB=2")
        XCTAssertThrowsError(try TerminalSettings.environment(fromLines: "A=1\nnothing")) {
            XCTAssertEqual($0 as? TerminalSettings.EnvironmentLineError, .noName(line: "nothing"))
        }
        XCTAssertThrowsError(try TerminalSettings.environment(fromLines: "A=1\nA=1")) {
            XCTAssertEqual($0 as? TerminalSettings.EnvironmentLineError, .twice(name: "A"))
        }
    }
}
