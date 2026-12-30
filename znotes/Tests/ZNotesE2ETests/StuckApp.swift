import XCTest

// An app that a test gives up on can tell why only while it is alive: every wait here reports before the test kills it.
//
// Nothing here may call `waitUntilExit`: it runs the main run loop, even for a process that has ended, and the loop takes
// events from the window server. That server not answering is one of the hangs that the report is for.

/// What macOS shows about a process that a test still waits for: its state and the stacks of its threads.
/// Empty if the process has ended.
func stuckReport(_ p: Process, seconds: Int = 3) -> String {
    guard p.isRunning else { return "" }
    let pid = String(p.processIdentifier)
    // The state first: it is there even if `sample` cannot look into the process.
    let state = output("/bin/ps", ["-o", "pid,ppid,stat,wchan,%cpu,time,etime,comm", "-p", pid])
    let stacks = output("/usr/bin/sample", [pid, String(seconds), "-mayDie", "-file", "/dev/stdout"])
    // Without the list of loaded libraries at the end: a thousand lines, and the frames above are already named.
    let graph = stacks.range(of: "\nBinary Images:").map { String(stacks[..<$0.lowerBound]) } ?? stacks
    // An app cannot start in a session whose window server has been replaced since the tests began: the start time shows it.
    // The state and the CPU time show a server that is there but stuck.
    let servers = output("/bin/ps", ["-axo", "pid,stat,%cpu,time,lstart,comm"]).split(separator: "\n").filter { $0.hasSuffix("/WindowServer") }
    return "=== the app is still running (\(pid))\n\(state)\(servers.joined(separator: "\n"))\n\(graph)\n=== end of the report on \(pid)\n"
}

func reportStuck(_ p: Process) {
    FileHandle.standardOutput.write(Data(stuckReport(p).utf8))
}

/// Waits until the app ends by itself; reports it if it does not.
func exits(_ p: Process, within seconds: TimeInterval = 30) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    reportStuck(p)
    return !p.isRunning
}

/// SIGKILL and the end of the process. If it does not end, the report tells whether macOS still has it, and the test
/// waits on: the next launch must not meet this one.
func killAndWait(_ p: Process) {
    kill(p.processIdentifier, SIGKILL)
    if exits(p) { return }
    XCTFail("the app is running 30 s after SIGKILL")
    while p.isRunning { Thread.sleep(forTimeInterval: 0.01) }
}

/// Waits for a file that the app writes; reports the app if the file does not come.
func appears(_ path: String, from p: Process, within seconds: TimeInterval = 30) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !FileManager.default.fileExists(atPath: path), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
    if FileManager.default.fileExists(atPath: path) { return true }
    reportStuck(p)
    return false
}

/// The output of a tool that gets a minute at most: a report must not become a hang of its own.
private func output(_ tool: String, _ arguments: [String]) -> String {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = arguments
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return "\(tool): \(error)\n" }
    let limit = DispatchWorkItem { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: limit)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    while p.isRunning { Thread.sleep(forTimeInterval: 0.01) }
    limit.cancel()
    return String(decoding: data, as: UTF8.self)
}

final class StuckAppTests: XCTestCase {
    func testReportOfARunningProcessHasItsStateAndStacks() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["120"]
        try p.run()
        defer { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        let report = stuckReport(p, seconds: 1)
        XCTAssertTrue(report.contains("STAT"), report)
        XCTAssertTrue(report.contains("/WindowServer"), report)
        XCTAssertTrue(report.contains("Call graph:"), report)
        XCTAssertTrue(p.isRunning, "the report leaves the process alone")
    }

    func testReportAndKillDoNotRunTheMainRunLoop() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["120"]
        try p.run()
        var ran = false
        let timer = Timer(timeInterval: 0, repeats: false) { _ in ran = true }
        RunLoop.main.add(timer, forMode: .default)
        defer { timer.invalidate() }
        XCTAssertNotEqual(stuckReport(p, seconds: 1), "")
        killAndWait(p)
        XCTAssertFalse(p.isRunning)
        XCTAssertFalse(ran, "the main run loop ran: a silent window server would hang the test there")
    }

    func testEndedProcessHasNoReport() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(stuckReport(p), "")
    }
}
