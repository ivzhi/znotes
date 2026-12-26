import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Colors from settings.json in a real window: editor, line numbers and the active tab.
final class ColorSettingsAppTests: XCTestCase {
    private var support: URL!
    private var app: AppController!
    private var wc: MainWindowController!
    private var editor: EditorController { wc.activeDocument!.editor! }

    override func setUpWithError() throws {
        _ = NSApplication.shared
        support = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-colors-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        setenv("ZNOTES_SUPPORT_DIR", support.path, 1)
        AppSettings().save()
        app = AppController()
        wc = app.makeWindow(frame: NSRect(x: 100, y: 100, width: 800, height: 500))
        let doc = app.makeUntitledDocument(text: "one\ntwo")
        EditorToolbarTests.keepAlive.append(contentsOf: [app!, wc!, doc])
        wc.addDocument(doc)
        wc.showWindow(nil)
    }

    override func tearDown() {
        for w in app.windowControllers { w.window?.close() }
        unsetenv("ZNOTES_SUPPORT_DIR")
        try? FileManager.default.removeItem(at: support)
    }

    private func hex(_ color: NSColor?, _ appearance: NSAppearance.Name) -> String {
        var s = "none"
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            guard let c = color?.usingColorSpace(.sRGB) else { return }
            s = String(format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()),
                       Int((c.blueComponent * 255).rounded()))
        }
        return s
    }

    private func assertColors(_ appearance: NSAppearance.Name, background: String, text: String, line: UInt = #line) throws {
        let ruler = try XCTUnwrap(editor.scrollView.verticalRulerView as? LineNumberRuler)
        for (name, c) in [("text view", editor.textView.backgroundColor), ("scroll view", editor.scrollView.backgroundColor),
                          ("line numbers", ruler.background), ("active tab", wc.tabBar.activeTabColor)] {
            XCTAssertEqual(hex(c, appearance), background, name, line: line)
        }
        let storage = try XCTUnwrap(editor.textView.textStorage)
        for i in 0..<storage.length {
            XCTAssertEqual(hex(storage.attribute(.foregroundColor, at: i, effectiveRange: nil) as? NSColor, appearance), text, line: line)
        }
        XCTAssertEqual(hex(editor.textView.typingAttributes[.foregroundColor] as? NSColor, appearance), text, line: line)
    }

    func testDefaults() throws {
        try assertColors(.aqua, background: "#FFFFFF", text: "#000000")
        try assertColors(.darkAqua, background: "#2E3440", text: "#D8DEE9")
    }

    func testSavedSettingsApplyToTheOpenTabWithoutTouchingTheDocument() throws {
        try SettingsStore().change([(["colors", "dark", "editorBackground"], .string("#102030"))])
        try SettingsStore().change([(["colors", "dark", "editorText"], .string("#FFEEDD"))])
        try SettingsStore().change([(["colors", "light", "editorText"], .string("oops"))])
        app.reloadSettings()
        try assertColors(.darkAqua, background: "#102030", text: "#FFEEDD")
        try assertColors(.aqua, background: "#FFFFFF", text: "#000000")
        let doc = try XCTUnwrap(wc.activeDocument)
        XCTAssertFalse(doc.isDirty)
        XCTAssertFalse(doc.undoManager.canUndo)
        editor.textView.insertText("new ", replacementRange: NSRange(location: 0, length: 0))
        try assertColors(.darkAqua, background: "#102030", text: "#FFEEDD")
    }

    func testHighlightingReadsOnTheDarkBackground() throws {
        let dark = ThemeColors.dark.editorBackground
        let tokens: [TokenKind] = [.keyword, .string, .comment, .number]
        for c in tokens.map({ Theme.color(for: $0) }) + [Theme.invisible, Theme.suspiciousInvisible] {
            let h = try XCTUnwrap(HexColor(hex(c, .darkAqua)))
            XCTAssertGreaterThanOrEqual(h.contrast(with: dark), 4.5, h.string)
        }
        // The light theme keeps the system colors.
        for (kind, c) in zip(tokens, [NSColor.systemPink, .systemRed, .systemGray, .systemBlue]) {
            XCTAssertEqual(hex(Theme.color(for: kind), .aqua), hex(c, .aqua))
        }
    }
}
