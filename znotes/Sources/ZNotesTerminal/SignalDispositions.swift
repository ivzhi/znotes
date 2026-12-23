import Foundation

/// `signal(SIGTERM, SIG_IGN)` in the app (so SIGTERM can flush the session) would survive `exec` and make the user's
/// shell and everything it starts ignore `kill`. Around `forkpty` such dispositions are reset to default and restored.
///
/// Risk, accepted: a SIGTERM arriving in the microseconds of that window ends the app without a final flush
/// (at most ~1 s of input is lost, the same as a crash). The signal mask is deliberately not touched: it is inherited too.
public enum SignalDispositions {
    /// Signals 1…31 currently set to `SIG_IGN`, except those that cannot be changed.
    public static func ignoredSignals() -> [Int32] {
        (1...31).filter { sig in
            guard sig != SIGKILL, sig != SIGSTOP else { return false }
            var cur = sigaction()
            guard sigaction(sig, nil, &cur) == 0 else { return false }
            return unsafeBitCast(cur.__sigaction_u.__sa_handler, to: Int.self) == 1 // SIG_IGN
        }
    }

    public static func withDefaultsForChild<T>(_ body: () -> T) -> T {
        let ignored = ignoredSignals()
        for s in ignored { signal(s, SIG_DFL) }
        defer { for s in ignored { signal(s, SIG_IGN) } }
        return body()
    }
}
