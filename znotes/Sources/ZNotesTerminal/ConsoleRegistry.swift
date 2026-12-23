import AppKit
import ZNotesCore

/// Every live console session of the app, over all windows. Used to end all shells on quit.
/// A foreground process group other than the shell's own that still has members (e.g. a program that ignores SIGHUP).
/// Collects a killed shell. SwiftTerm's own reaper is cancelled once the PTY is closed, and a zombie still answers `kill(pid, 0)`.
private func reap(_ pid: Int32, timeout: TimeInterval = 1) {
    let end = Date().addingTimeInterval(timeout)
    var status: Int32 = 0
    while Date() < end {
        let r = waitpid(pid, &status, WNOHANG)
        if r == pid || r == -1 { return }
        usleep(5_000)
    }
}

private func groupExists(_ pgid: Int32, shell: Int32) -> Bool { pgid > 0 && pgid != shell && killpg(pgid, 0) == 0 }

final class ConsoleRegistry {
    static let shared = ConsoleRegistry()
    private var sessions: [ObjectIdentifier: ConsoleSession] = [:]

    func add(_ s: ConsoleSession) { sessions[ObjectIdentifier(s)] = s }
    func remove(_ s: ConsoleSession) { sessions.removeValue(forKey: ObjectIdentifier(s)) }
    var all: [ConsoleSession] { Array(sessions.values) }

    /// "name (pid)" of every tab whose foreground process is not its shell.
    func busyDescriptions() -> [String] {
        all.filter { $0.isBusy }.map { s in
            let fg = s.foregroundPid
            return "\(ProcessProbe.name(fg) ?? "?") (\(fg))"
        }.sorted()
    }

    func terminateAll() { Self.terminate(all) }

    fileprivate static func killSurvivingGroups(_ groups: [Int32], shells: [Int32]) {
        for (g, shell) in zip(groups, shells) where groupExists(g, shell: shell) { killpg(g, SIGKILL) }
    }

    /// SIGHUP to every shell, one shared deadline (polling `kill(pid, 0)`-style liveness), then SIGKILL to what is left:
    /// the foreground process group and the shell. `waitpid` is not used: SwiftTerm reaps the children itself.
    static func terminate(_ list: [ConsoleSession], deadline: TimeInterval = 0.5) {
        let live = list.filter { $0.isAlive }
        let groups = live.map { $0.foregroundPid }
        for s in live { s.hangUp() }
        let end = Date().addingTimeInterval(deadline)
        while Date() < end, live.contains(where: { ProcessProbe.isAlive($0.shellPid) }) {
            usleep(10_000)
        }
        for s in live where ProcessProbe.isAlive(s.shellPid) { s.forceKill() }
        Self.killSurvivingGroups(groups, shells: live.map { $0.shellPid })
        for s in live { s.markTerminated() }
        for s in live where !ProcessProbe.isAlive(s.shellPid) { reap(s.shellPid, timeout: 0.05) }
    }

    /// Same sequence without blocking the caller: used when one tab is closed.
    static func terminateAsync(_ list: [ConsoleSession], deadline: TimeInterval = 0.5) {
        let live = list.filter { $0.isAlive }
        for s in live { s.hangUp() }
        let pids = live.map { ($0.shellPid, $0.foregroundPid) }
        DispatchQueue.global(qos: .utility).async {
            let end = Date().addingTimeInterval(deadline)
            while Date() < end, pids.contains(where: { ProcessProbe.isAlive($0.0) || groupExists($0.1, shell: $0.0) }) { usleep(10_000) }
            for (shell, fg) in pids {
                if groupExists(fg, shell: shell) { killpg(fg, SIGKILL) }
                if ProcessProbe.isAlive(shell) { kill(shell, SIGKILL) }
                reap(shell)
            }
            DispatchQueue.main.async { for s in live { s.markTerminated() } }
        }
    }
}

extension ConsoleSession {
    /// SIGHUP to the shell and, if something else runs in the foreground, to that process group.
    func hangUp() {
        let fg = foregroundPid
        if fg > 0, fg != shellPid { killpg(fg, SIGHUP) }
        kill(shellPid, SIGHUP)
    }

    func forceKill() {
        let fg = foregroundPid
        if fg > 0 { killpg(fg, SIGKILL) }
        kill(shellPid, SIGKILL)
    }

    /// After a forced end: stop reading, close the PTY without signalling a pid that may be gone.
    func markTerminated() {
        guard !exited else { return }
        exited = true
        view.process.terminate() // closes the PTY master; the SIGTERM it sends goes to a process that is already dying
        ConsoleRegistry.shared.remove(self)
    }
}
