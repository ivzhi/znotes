import AppKit
import XCTest

/// Runs scripts in the real app with the built-in Markdown plugin. Needs plugins/markdown/build.sh.
class MarkdownTestCase: XCTestCase {
    var root: URL!
    let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let id = "dev.znotes.markdown"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-markdown-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // MARK: Steps

    func open(_ url: URL) -> [String: Any] { ["op": "open", "path": url.path] }
    func pause(_ ms: Int) -> [String: Any] { ["op": "wait", "ms": ms] }
    /// All changes so far are in the session on the disk.
    var sessionWritten: [String: Any] { ["op": "session-wait"] }
    /// The scroll position of a restored tab is not corrected any more.
    var placeRestored: [String: Any] { ["op": "place-wait"] }
    /// Waits until a part of `ui` contains one text, or does not contain another one any more.
    func uiUntil(_ key: String, has text: String? = nil, hasNot pattern: String? = nil) -> [String: Any] {
        var step: [String: Any] = ["op": "ui-wait", "name": key]
        step["text"] = text
        step["pattern"] = pattern
        return step
    }
    /// The plugin is turned off and has taken its buttons away.
    var pluginIsOff: [String: Any] { uiUntil("toolbar", hasNot: "\"id\":\"split\"") }
    /// The worker of the plugin runs. A test that is sure of it checks here the name that `nobodyOwesAnswers` looks for:
    /// after a renaming of the thread that wait would end at once.
    var workerRuns: [String: Any] { ["op": "thread-wait", "name": worker, "text": "runs"] }
    private var worker: String { "znotes-markdown" } // plugins/markdown/src/worker.rs
    /// Nothing can come from the plugin that was turned off: its worker is over. The pause is for the page, whose last
    /// answers have no event of their own.
    var nobodyOwesAnswers: [[String: Any]] { [["op": "thread-wait", "name": worker], pause(1000)] }
    /// The window of a link, an image or a table: `want` is a part of `test-form-state`.
    func formUntil(_ want: String) -> [String: Any] {
        ["op": "pluginUntil", "name": "\(id)/test-form-state", "path": path("until-\(UUID().uuidString)"), "pattern": want]
    }

    /// What the user sees → `<name>.ui`; what the plugin knows → `<name>.md`.
    func ui(_ name: String) -> [String: Any] { ["op": "pluginState", "path": path(name + ".ui")] }
    func md(_ name: String) -> [String: Any] { command("test-state", path(name + ".md.json")) }

    func command(_ name: String, _ argument: String? = nil) -> [String: Any] {
        var step: [String: Any] = ["op": "pluginCommand", "name": "\(id)/\(name)"]
        if let argument { step["text"] = argument }
        return step
    }

    // The steps that ask the page wait until it is loaded. The app itself gives a silent page 10 s: they wait longer.

    /// Waits until the value of a JavaScript expression in the page contains `want`.
    func until(_ js: String, _ want: String, timeout: Double = 20) -> [String: Any] {
        ["op": "pluginUntil", "name": "\(id)/test-eval", "path": path("until-\(UUID().uuidString)"), "text": js, "pattern": want, "timeout": timeout]
    }

    func state(_ want: String, timeout: Double = 10) -> [String: Any] {
        ["op": "pluginUntil", "name": "\(id)/test-state", "path": path("until-\(UUID().uuidString)"), "pattern": want, "timeout": timeout]
    }

    /// The page takes a short message away after 4 s. If znotes stands still for longer than that right after a command, a
    /// step that looks at the page comes too late. So the page remembers its messages from here on, for `noted`.
    var rememberNotes: [String: Any] {
        until("""
        (() => { const note = document.getElementById('note'); globalThis.noted = [];
          new MutationObserver(() => { if (note.textContent) noted.push(note.textContent); }).observe(note, { childList: true });
          return 'remembers'; })()
        """, "remembers")
    }
    /// Waits until the page has shown this message, also if it is gone already. Needs `rememberNotes` before the command.
    func noted(_ want: String) -> [String: Any] { until("noted.join('\\n')", want) }

    /// The value of a JavaScript expression → `<name>.js`.
    func eval(_ js: String, _ name: String) -> [String: Any] {
        ["op": "pluginUntil", "name": "\(id)/test-eval", "path": path(name + ".js"), "text": js, "pattern": "", "timeout": 20]
    }

    // MARK: Files and results

    func png(_ name: String, _ width: Int, _ height: Int, noise: Bool = false) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        if noise, let pixels = rep.bitmapData { arc4random_buf(pixels, rep.bytesPerRow * height) }
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        if !name.isEmpty {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        return data
    }

    func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    func file(_ name: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func json(_ name: String) throws -> [String: Any] {
        let url = root.appendingPathComponent(name.hasSuffix(".md") ? name + ".json" : name)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any], name)
    }

    func value(_ name: String) throws -> String { try String(contentsOf: root.appendingPathComponent(name + ".js"), encoding: .utf8) }
    func panel(_ name: String) throws -> [String: Any] { try XCTUnwrap(json(name + ".ui")["panel"] as? [String: Any], name) }
    func toolbar(_ name: String) throws -> [String] {
        try XCTUnwrap(json(name + ".ui")["toolbar"] as? [[String: Any]]).compactMap { $0["id"] as? String }
    }
    func pressed(_ name: String) throws -> [String] {
        try XCTUnwrap(json(name + ".ui")["toolbar"] as? [[String: Any]]).filter { $0["on"] as? Bool == true }.compactMap { $0["id"] as? String }
    }
    func titles(_ menu: [[String: Any]]) -> [String] {
        menu.flatMap { [$0["title"] as? String ?? ""] + titles($0["items"] as? [[String: Any]] ?? []) }
    }

    // MARK: App

    func wait(for name: String) {
        let deadline = Date().addingTimeInterval(60)
        while !FileManager.default.fileExists(atPath: path(name)), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    }

    /// `during` gets the number of the process again and again while the app runs, and once right before it is killed.
    func launch(_ steps: [[String: Any]], env extra: [String: String] = [:], killWhen: String? = nil, arguments: [String] = [], during: ((pid_t) -> Void)? = nil,
                        file: StaticString = #filePath, line: UInt = #line) throws {
        let script = root.appendingPathComponent("script-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: steps + [["op": "quit"]]).write(to: script)
        let log = root.appendingPathComponent("log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let p = Process()
        p.executableURL = try binary()
        p.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = try makeTestHome(in: root)
        env["ZNOTES_SUPPORT_DIR"] = path("support")
        env["ZNOTES_BUILTIN_PLUGINS_DIR"] = try dist().path
        env["ZNOTES_LANG"] = "ru"
        env["ZNOTES_TEST_SCRIPT"] = script.path
        p.environment = env.merging(extra) { $1 }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = try FileHandle(forWritingTo: log)
        try p.run()
        if let killWhen {
            wait(for: killWhen)
            if !FileManager.default.fileExists(atPath: path(killWhen)) { reportStuck(p) }
            during?(p.processIdentifier)
            killAndWait(p)
            return
        }
        let deadline = Date().addingTimeInterval(90)
        while p.isRunning, Date() < deadline {
            during?(p.processIdentifier)
            Thread.sleep(forTimeInterval: 0.05)
        }
        if p.isRunning { reportStuck(p); killAndWait(p); XCTFail("app did not quit", file: file, line: line) }
        let why = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").filter { $0.contains("znotes") }.suffix(4).joined(separator: "\n") ?? ""
        XCTAssertEqual(p.terminationReason, .exit, why, file: file, line: line)
        XCTAssertEqual(p.terminationStatus, 0, "a wait step timed out: \(why)", file: file, line: line)
    }

    func dist() throws -> URL {
        let dist = packageRoot.appendingPathComponent("plugins/markdown/dist")
        guard FileManager.default.fileExists(atPath: dist.appendingPathComponent("\(id)/plugin.json").path) else {
            if ProcessInfo.processInfo.environment["ZNOTES_RUST_REQUIRED"] == "1" { XCTFail("the Markdown plugin is not built") }
            throw XCTSkip("the Markdown plugin is not built (plugins/markdown/build.sh)")
        }
        return dist
    }

    func binary() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["ZNOTES_BINARY"] { return URL(fileURLWithPath: p) }
        let candidate = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("znotes")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        if env["ZNOTES_E2E_REQUIRED"] == "1" { XCTFail("znotes binary not found at \(candidate.path)") }
        throw XCTSkip("znotes binary not built")
    }

    /// The C fixture with two panels in every tab.
    func cFixture() throws -> URL {
        let folder = root.appendingPathComponent("fixture-plugin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["clang", "-dynamiclib", "-O1", "-DFIX_PANELS",
                       "-I", packageRoot.appendingPathComponent("Sources/ZNotesPluginABI/include").path,
                       packageRoot.appendingPathComponent("Tests/Fixtures/ZNTestPluginC/fixture.c").path,
                       "-o", folder.appendingPathComponent("libfixture.dylib").path]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        _ = try file("fixture-plugin/plugin.json", """
        {"id": "dev.znotes.fixture", "name": "Fixture", "version": "1.0.0", "api_version": 1, "library": "libfixture.dylib",
         "permissions": ["editor.read", "editor.write", "ui"], "activation": "global"}
        """)
        return folder
    }
}

/// What macOS tells about a running process.
enum ProcessInspector {
    /// Processes started by this one that have this name.
    static func children(of pid: pid_t, named name: String) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 1000)
        let count = proc_listchildpids(pid, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return pids.prefix(max(0, Int(count))).filter { self.name(of: $0) == name }
    }

    static func name(of pid: pid_t) -> String {
        var name = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &name, UInt32(name.count)) > 0 ? String(cString: name) : ""
    }

    /// Names of its threads.
    static func threads(of pid: pid_t) -> [String] {
        var ids = [UInt64](repeating: 0, count: 1000)
        let size = proc_pidinfo(pid, PROC_PIDLISTTHREADS, 0, &ids, Int32(ids.count * MemoryLayout<UInt64>.size))
        return ids.prefix(max(0, Int(size)) / MemoryLayout<UInt64>.size).compactMap { id in
            var info = proc_threadinfo()
            guard proc_pidinfo(pid, PROC_PIDTHREADINFO, id, &info, Int32(MemoryLayout<proc_threadinfo>.size)) > 0 else { return nil }
            return withUnsafeBytes(of: info.pth_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    /// Seconds of the processor it has used, without its children.
    static func work(of pid: pid_t) -> Double {
        var usage = rusage_info_v0()
        let known = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V0, $0) == 0 }
        }
        var base = mach_timebase_info()
        guard known, mach_timebase_info(&base) == KERN_SUCCESS else { return 0 }
        return Double(usage.ri_user_time + usage.ri_system_time) * Double(base.numer) / Double(base.denom) / 1e9
    }
}

/// Counts connections to a local port. With `answer`: a web server that has this PNG at every address.
final class CountingServer {
    let port: UInt16
    private let socket: Int32
    private var accepted: [Double] = []
    private var asked: [String] = []
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)

    /// When the connections came (Unix time).
    var times: [Double] { lock.withLock { accepted } }
    /// Paths of the requests.
    var paths: [String] { lock.withLock { asked } }

    /// `reply` makes the whole answer from the path instead of an image; `endless`: paths whose answer never ends.
    init(answer: Data? = nil, delay: Double = 0, endless: Set<String> = [], reply: ((String) -> Data)? = nil) throws {
        socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let s = socket
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, size) == 0 && listen(s, 64) == 0 && getsockname(s, $0, &size) == 0 }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(socket, nil, nil)
                if c < 0 { break }
                lock.withLock { accepted.append(Date().timeIntervalSince1970) }
                guard answer != nil || reply != nil else { close(c); continue }
                Thread.detachNewThread {
                    var on: Int32 = 1
                    setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                    var request = [UInt8](repeating: 0, count: 8192)
                    let count = max(0, recv(c, &request, request.count, 0))
                    let words = String(decoding: request.prefix(count), as: UTF8.self).split(separator: " ")
                    let path = words.count > 1 ? String(words[1]) : ""
                    self.lock.withLock { self.asked.append(path) }
                    Thread.sleep(forTimeInterval: delay)
                    let all = reply?(path) ?? Self.reply(answer ?? Data())
                    _ = all.withUnsafeBytes { Self.send(c, $0) }
                    if endless.contains(path) {
                        let more = Data(count: 1 << 20)
                        while more.withUnsafeBytes({ Self.send(c, $0) }) {}
                    }
                    close(c)
                }
            }
            done.signal()
        }
    }

    static func reply(_ body: Data, status: String = "200 OK", type: String = "image/png", headers: String = "") -> Data {
        Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(headers)Connection: close\r\n\r\n".utf8) + body
    }

    /// The whole of it: a socket may take only a part at a time.
    private static func send(_ socket: Int32, _ data: UnsafeRawBufferPointer) -> Bool {
        var sent = 0
        while sent < data.count {
            let n = Darwin.send(socket, data.baseAddress! + sent, data.count - sent, 0)
            guard n > 0 else { return false }
            sent += n
        }
        return true
    }

    func stop() -> Int {
        shutdown(socket, SHUT_RDWR)
        close(socket)
        _ = done.wait(timeout: .now() + 2)
        return times.count
    }
}
