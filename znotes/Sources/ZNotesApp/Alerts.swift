import AppKit

/// Single entry for blocking alerts. In tests `ZNOTES_TEST_ALERT_ANSWER=first|second|third` answers without a window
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
        return testResponse(id) ?? alert.runModal()
    }

    /// The same as a sheet. The answer of a test comes later too, as a user's does.
    static func presentSheet(id: String, _ alert: NSAlert, for window: NSWindow,
                             completion: @escaping (NSApplication.ModalResponse) -> Void = { _ in }) {
        shown.append(id)
        if let response = testResponse(id) {
            DispatchQueue.main.async { completion(response) }
        } else {
            alert.beginSheetModal(for: window, completionHandler: completion)
        }
    }

    private static func testResponse(_ id: String) -> NSApplication.ModalResponse? {
        switch testAnswer(id) {
        case "first": .alertFirstButtonReturn
        case "second": .alertSecondButtonReturn
        case "third": .alertThirdButtonReturn
        default: nil
        }
    }

    /// Record-only variant for alerts shown as sheets or logged in test mode.
    static func note(id: String) { shown.append(id) }
}
