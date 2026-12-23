import AppKit

/// Single entry for blocking alerts. In tests `ZNOTES_TEST_ALERT_ANSWER=first|second` answers without a window
/// and every alert id is recorded for the dump.
enum Alerts {
    private(set) static var shown: [String] = []
    static var testAnswer: String? { ProcessInfo.processInfo.environment["ZNOTES_TEST_ALERT_ANSWER"] }

    @discardableResult
    static func present(id: String, _ alert: NSAlert) -> NSApplication.ModalResponse {
        shown.append(id)
        switch testAnswer {
        case "first": return .alertFirstButtonReturn
        case "second": return .alertSecondButtonReturn
        default: return alert.runModal()
        }
    }

    /// Record-only variant for alerts shown as sheets or logged in test mode.
    static func note(id: String) { shown.append(id) }
}
