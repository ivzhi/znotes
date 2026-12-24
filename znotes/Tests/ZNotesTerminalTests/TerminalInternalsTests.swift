import AppKit
import Darwin
import XCTest
import ZNotesCore
@testable import ZNotesTerminal

final class SignalDispositionsTests: XCTestCase {
    private func isIgnored(_ sig: Int32) -> Bool {
        var cur = sigaction()
        sigaction(sig, nil, &cur)
        return unsafeBitCast(cur.__sigaction_u.__sa_handler, to: Int.self) == 1
    }

    func testDefaultsInsideTheBlockAndRestoredAfter() {
        let before = signal(SIGUSR2, SIG_IGN)
        defer { signal(SIGUSR2, before) }
        XCTAssertTrue(isIgnored(SIGUSR2))
        let inside = SignalDispositions.withDefaultsForChild { isIgnored(SIGUSR2) }
        XCTAssertFalse(inside, "SIG_DFL while the shell is forked")
        XCTAssertTrue(isIgnored(SIGUSR2), "SIG_IGN is back afterwards")
    }

    func testSigtermIsCoveredToo() {
        let before = signal(SIGTERM, SIG_IGN)
        defer { signal(SIGTERM, before) }
        XCTAssertFalse(SignalDispositions.withDefaultsForChild { isIgnored(SIGTERM) })
        XCTAssertTrue(isIgnored(SIGTERM))
    }
}

final class ProcessProbeTests: XCTestCase {
    func testAliveCwdAndName() throws {
        XCTAssertTrue(ProcessProbe.isAlive(getpid()))
        XCTAssertFalse(ProcessProbe.isAlive(0))
        XCTAssertEqual(ProcessProbe.cwd(getpid()).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath().path)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try p.run()
        XCTAssertTrue(ProcessProbe.isAlive(p.processIdentifier))
        XCTAssertEqual(ProcessProbe.name(p.processIdentifier), "sleep")
        p.terminate()
        p.waitUntilExit()
        XCTAssertFalse(ProcessProbe.isAlive(p.processIdentifier))
    }

    func testZombieCountsAsDead() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try p.run()
        let deadline = Date().addingTimeInterval(3)
        // Not reaped yet (no waitUntilExit): a zombie until the Process machinery collects it.
        while ProcessProbe.isAlive(p.processIdentifier), Date() < deadline { usleep(5000) }
        XCTAssertFalse(ProcessProbe.isAlive(p.processIdentifier))
    }
}

final class InheritedDescriptorsTests: XCTestCase {
    func testMarksOpenDescriptorsCloseOnExec() throws {
        let fd = Darwin.open("/dev/null", O_RDONLY) // no O_CLOEXEC, like the Metal cache files
        XCTAssertGreaterThan(fd, 2)
        defer { close(fd) }
        XCTAssertTrue(InheritedDescriptors.open().contains(fd))
        XCTAssertEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, 0)
        XCTAssertGreaterThanOrEqual(InheritedDescriptors.markCloseOnExec(), 1)
        XCTAssertNotEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, 0)
        XCTAssertFalse(InheritedDescriptors.open().contains(0), "0-2 stay inheritable")
    }
}

final class ConsoleTextTests: XCTestCase {
    /// Reading only the last rows gives the same rows as the whole text, before and after the scrollback overflows.
    func testLastRowsMatchTheEndOfTheWholeText() {
        var settings = TerminalSettings()
        settings.scrollbackLines = 100
        let session = ConsoleSession(cwd: "/", settings: settings, font: .monospacedSystemFont(ofSize: 12, weight: .regular))
        defer { ConsoleRegistry.shared.remove(session) }
        var printed = 0
        for count in [3, 50, 500] {
            for _ in 0..<count { printed += 1; session.view.feed(text: "line \(printed)\r\n") }
            var all = session.text.components(separatedBy: "\n")
            all.removeLast() // the text ends with a line break
            XCTAssertTrue(all.contains("line \(printed)"))
            for rows in [1, 40, 10_000] {
                XCTAssertEqual(session.text(lastRows: rows).components(separatedBy: "\n"), Array(all.suffix(rows)), "\(printed) lines, \(rows) rows")
            }
        }
    }
}
