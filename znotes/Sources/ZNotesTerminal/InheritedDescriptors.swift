import Darwin

/// `forkpty` + `exec` keeps every descriptor of the app that lacks `FD_CLOEXEC` open in the user's shell and in
/// everything it starts (e.g. the Metal shader cache that Core Animation opens once a tab is drawn). Before the fork
/// all descriptors from 3 up are marked close-on-exec; the app itself never calls `exec`, so nothing changes for it.
///
/// Risk, accepted: a descriptor another thread opens without `O_CLOEXEC` between this call and the fork still leaks.
public enum InheritedDescriptors {
    /// Open descriptors of this process from 3 up.
    public static func open() -> [Int32] {
        let pid = getpid()
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let got = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return [] }
        return fds.prefix(Int(got) / stride).map(\.proc_fd).filter { $0 > 2 }
    }

    /// Sets `FD_CLOEXEC` on every open descriptor from 3 up. Returns how many were changed.
    @discardableResult
    public static func markCloseOnExec() -> Int {
        var changed = 0
        for fd in open() {
            let flags = fcntl(fd, F_GETFD)
            if flags >= 0, flags & FD_CLOEXEC == 0, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0 { changed += 1 }
        }
        return changed
    }
}
