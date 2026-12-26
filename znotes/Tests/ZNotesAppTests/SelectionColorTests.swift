import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Background of the selected text: softer than the system one in the dark theme, so that the highlighting reads on it.
final class SelectionColorTests: XCTestCase {
    /// Tests run in an app that is not active, so no window of theirs is really the key one.
    private final class Window: NSWindow {
        var key = true
        override var isKeyWindow: Bool { key }
    }

    private var doc: Document!
    private var editor: EditorController!
    private var tv: ZTextView { editor.textView }
    private var window: Window!

    private func make(_ text: String, _ appearance: NSAppearance.Name, settings: AppSettings = AppSettings()) {
        _ = NSApplication.shared
        var settings = settings
        settings.highlightCurrentLine = false
        doc = Document(text: text, fileURL: URL(fileURLWithPath: "/tmp/a.js"))
        editor = doc.makeEditorIfNeeded(settings: settings)
        window = Window(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = editor.scrollView
        window.layoutIfNeeded()
        window.makeFirstResponder(tv)
    }

    override func tearDown() {
        window?.close()
        super.tearDown()
    }

    private func hex(_ color: NSColor, _ appearance: NSAppearance.Name) throws -> HexColor {
        var c: NSColor?
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance { c = color.usingColorSpace(.sRGB) }
        return hex(try XCTUnwrap(c))
    }

    private func hex(_ c: NSColor) -> HexColor {
        func byte(_ v: CGFloat) -> UInt32 { UInt32((v * 255).rounded()) }
        return HexColor(rgb: byte(c.redComponent) << 16 | byte(c.greenComponent) << 8 | byte(c.blueComponent))
    }

    /// What the text view draws behind the text, in the middle of the character at `location`.
    private func drawn(at location: Int) throws -> HexColor {
        let size = tv.bounds.size
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        tv.effectiveAppearance.performAsCurrentDrawingAppearance { tv.drawBackground(in: tv.bounds) }
        let place = try XCTUnwrap(tv.caretRect(at: location))
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        return hex(try XCTUnwrap(image.colorAt(x: Int(place.minX + 4), y: Int(place.midY))))
    }

    /// The selection colors of macOS 26 in the dark theme for every accent color; the graphite one is translucent.
    private static let system: [(name: String, color: NSColor)] = [
        ("blue", 0x3F638B), ("purple", 0x705771), ("pink", 0x89576E), ("red", 0x8B5759), ("orange", 0x896647), ("yellow", 0x8B7A3F),
        ("green", 0x5C7654),
    ].map { ($0.0, Theme.color(HexColor(rgb: $0.1))) } + [
        ("graphite", NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.25)), ("of this Mac", .selectedTextBackgroundColor),
    ]

    func testHighlightingReadsOnEverySystemSelection() throws {
        let dark = NSAppearance(named: .darkAqua)!, background = ThemeColors.dark.editorBackground
        for (name, color) in Self.system {
            let selection = try hex(Theme.softened(color, on: background, dark), .darkAqua)
            XCTAssertGreaterThanOrEqual(selection.contrast(with: background), 1.4, name)
            for kind in [TokenKind.keyword, .string, .comment, .number, .tag, .attribute] {
                let text = try hex(Theme.color(for: kind), .darkAqua)
                XCTAssertGreaterThanOrEqual(text.contrast(with: selection), kind == .comment ? 4.5 : 4, "\(kind) on \(name) \(selection.string)")
            }
        }
    }

    /// The plain selection is drawn by the system with the color of `selectedTextAttributes`.
    private func plainSelection(_ appearance: NSAppearance.Name) throws -> HexColor {
        try hex(try XCTUnwrap(tv.selectedTextAttributes[.backgroundColor] as? NSColor), appearance)
    }

    func testEverySelectionHasTheSameColor() throws {
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            make("// one line\n// two line\n", appearance)
            let color = try plainSelection(appearance)
            if appearance == .aqua {
                XCTAssertEqual(color, try hex(.selectedTextBackgroundColor, .aqua), "the light theme has the system color")
            } else {
                XCTAssertEqual(color, try hex(Theme.softened(.selectedTextBackgroundColor, on: ThemeColors.dark.editorBackground,
                                                             NSAppearance(named: .darkAqua)!), .darkAqua))
            }
            let inactive = try hex(.unemphasizedSelectedTextBackgroundColor, appearance)
            tv.setBlock(BlockSelection(anchorLine: 0, anchorColumn: 0, headLine: 1, headColumn: 6))
            XCTAssertEqual(try drawn(at: 4), color, "block")
            window.key = false
            XCTAssertEqual(try drawn(at: 4), inactive, "block in an inactive window")
            window.key = true
            tv.setBlock(nil)
            tv.setSelections([NSRange(location: 0, length: 6), NSRange(location: 12, length: 6)])
            XCTAssertEqual(try drawn(at: 15), color, "second selection")
            window.key = false
            XCTAssertEqual(try drawn(at: 15), inactive, "second selection in an inactive window")
            window.close()
        }
    }

    func testSelectionFollowsTheBackgroundOfTheSettings() throws {
        make("// one", .darkAqua)
        let before = try plainSelection(.darkAqua)
        var settings = AppSettings()
        settings.colors.dark.editorBackground = HexColor(rgb: 0x101010)
        editor.apply(settings: settings)
        let after = try plainSelection(.darkAqua)
        XCTAssertNotEqual(after, before)
        XCTAssertGreaterThanOrEqual(after.contrast(with: HexColor(rgb: 0x101010)), 1.4)
    }
}
