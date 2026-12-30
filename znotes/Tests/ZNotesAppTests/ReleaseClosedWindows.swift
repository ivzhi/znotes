import AppKit
import XCTest
@testable import ZNotesApp

/// Windows and apps of finished tests stay alive (`EditorToolbarTests.keepAlive`), and every window keeps the views and
/// layers of its editors. All the tests run in one process, so each drawing went through all of them: tests at the end of
/// the run took many times longer than alone. After a test a closed window gives its views up.
private final class ReleaseClosedWindows: NSObject, XCTestObservation {
    func testCaseDidFinish(_ testCase: XCTestCase) {
        MainActor.assumeIsolated {
            // Only windows that a test makes anew: panels of the app may be shared by several tests.
            for window in NSApplication.shared.windows where !window.isVisible && (window is MainWindow || window is DecorationTestWindow || window is SettingsPanel) {
                window.contentView = NSView()
            }
        }
    }
}

/// Read it where a window is kept alive: the first read registers the cleanup, whatever tests are run.
@MainActor let releaseClosedWindows: Void = XCTestObservationCenter.shared.addTestObserver(ReleaseClosedWindows())
