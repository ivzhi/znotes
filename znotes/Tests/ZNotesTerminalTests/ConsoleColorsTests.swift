import AppKit
import XCTest
@testable import ZNotesCore
@testable import ZNotesTerminal

/// Draws the real terminal view (no shell) and looks at the pixels.
final class ConsoleColorsTests: XCTestCase {
    private var session: ConsoleSession!
    private var window: NSWindow!
    private var view: ZConsoleView { session.view }

    override func setUp() {
        _ = NSApplication.shared
        session = ConsoleSession(cwd: "/", settings: TerminalSettings(), font: .monospacedSystemFont(ofSize: 13, weight: .regular))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.colorSpace = .sRGB
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        // Output printed before any theme change: a row of blue (4) and a row of bright red (9) background.
        view.feed(text: "\u{1b}[44m" + String(repeating: " ", count: 40) + "\u{1b}[0m\r\n\u{1b}[101m" + String(repeating: " ", count: 40) + "\u{1b}[0m\r\n")
    }

    override func tearDown() {
        ConsoleRegistry.shared.remove(session)
        window.close()
    }

    /// Colors of the first two rows and of the empty area below.
    private func assertShows(_ t: ThemeColors, _ what: String, line: UInt = #line) throws {
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width), pixelsHigh: Int(view.bounds.height),
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: .sRGB))
        view.cacheDisplay(in: view.bounds, to: rep)
        // The view draws cells; the area without text is the background of its layer.
        let empty = try XCTUnwrap(view.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) }?.usingColorSpace(.sRGB))
        for (name, c, want) in [("blue row", rep.colorAt(x: 100, y: 8), t.terminalAnsi[4]),
                                ("bright red row", rep.colorAt(x: 100, y: 24), t.terminalAnsi[9]),
                                ("empty area", empty, t.terminalBackground)] {
            let c = try XCTUnwrap(c)
            for (got, w) in [(c.redComponent, want.red), (c.greenComponent, want.green), (c.blueComponent, want.blue)] {
                XCTAssertEqual(Double(got) * 255, Double(w), accuracy: 2, "\(what), \(name): \(c), expected \(want.string)", line: line)
            }
        }
        XCTAssertEqual(view.nativeForegroundColor.redComponent * 255, CGFloat(t.terminalText.red), accuracy: 0.5, what, line: line)
    }

    func testPrintedOutputFollowsTheTheme() throws {
        try assertShows(.light, "light")
        window.appearance = NSAppearance(named: .darkAqua)
        try assertShows(.dark, "dark")
        window.appearance = NSAppearance(named: .aqua)
        try assertShows(.light, "light again")
    }

    func testTabOutsideTheWindowCatchesUp() throws {
        window.contentView = NSView()
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        try assertShows(.dark, "shown after the change")
    }

    func testNewSettingsApplyToPrintedOutput() throws {
        var c = ColorSettings()
        c.light.terminalBackground = HexColor(rgb: 0x112233)
        c.light.terminalAnsi[4] = HexColor(rgb: 0x445566)
        view.colors = c
        try assertShows(c.light, "custom")
    }
}
