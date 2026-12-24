import AppKit

/// Single entry for blocking alerts. In tests `ZNOTES_TEST_ALERT_ANSWER=first|second` answers without a window
/// (`first,quitWithRunningProcesses=second`: another answer for that alert) and every alert id is recorded for the dump.
enum Alerts {
    private(set) static var shown: [String] = []
    private static func testAnswer(_ id: String) -> String? {
        let answers = ProcessInfo.processInfo.environment["ZNOTES_TEST_ALERT_ANSWER"]?.split(separator: ",").map(String.init) ?? []
        return answers.first { $0.hasPrefix(id + "=") }.map { String($0.dropFirst(id.count + 1)) } ?? answers.first { !$0.contains("=") }
    }

    @discardableResult
    static func present(id: String, _ alert: NSAlert) -> NSApplication.ModalResponse {
        shown.append(id)
        switch testAnswer(id) {
        case "first": return .alertFirstButtonReturn
        case "second": return .alertSecondButtonReturn
        default: return alert.runModal()
        }
    }

    /// Record-only variant for alerts shown as sheets or logged in test mode.
    static func note(id: String) { shown.append(id) }
}
