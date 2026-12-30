import AppKit
import XCTest

extension XCTestCase {
    /// NSSplitView and text views track a drag inside `mouseDown` and wait for the next mouse event without a time limit,
    /// and in CI a posted button release once never arrived (IVZH-359). `press` is such a `mouseDown`: if it has not
    /// returned in time, the test fails and the button is released, again and again until the view lets go.
    func withDragDeadline(_ seconds: TimeInterval = 5, releaseAt location: NSPoint, in window: NSWindow,
                          file: StaticString = #filePath, line: UInt = #line, _ press: () -> Void) {
        var failed = false
        let timer = Timer(fire: Date().addingTimeInterval(seconds), interval: 0.5, repeats: true) { _ in
            if !failed {
                failed = true
                XCTFail("the drag did not end in \(seconds) s: its button release never arrived", file: file, line: line)
            }
            NSApp.postEvent(NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!, atStart: false)
        }
        // The common modes include the one in which a view tracks the mouse.
        RunLoop.current.add(timer, forMode: .common)
        defer { timer.invalidate() }
        press()
    }
}
