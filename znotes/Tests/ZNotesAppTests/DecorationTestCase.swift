import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// Gives the view the test's own mouse events: the application's queue converts their coordinates (see `LongLineTests`).
final class DecorationTestWindow: NSWindow {
    var events: [NSEvent] = []
    /// Runs before the view gets its next event.
    var onNext: () -> Void = {}
    /// Tests run in an app that is not active, so none of its windows is really the key one. nil: as the system says.
    var key: Bool?
    override var isKeyWindow: Bool { key ?? super.isKeyWindow }

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?, inMode mode: RunLoop.Mode,
                            dequeue: Bool) -> NSEvent? {
        guard let first = events.first else { return super.nextEvent(matching: mask, until: expiration, inMode: mode, dequeue: dequeue) }
        onNext()
        guard mask.contains(NSEvent.EventTypeMask(type: first.type)) else { return nil }
        if dequeue { events.removeFirst() }
        return first
    }

    override func postEvent(_ event: NSEvent, atStart flag: Bool) { events.insert(event, at: flag ? 0 : events.count) }
}

/// A document with decorations in a real window.
class DecorationTestCase: XCTestCase {
    var doc: Document!
    var editor: EditorController!
    var tv: ZTextView { editor.textView }
    var window: DecorationTestWindow!

    override func tearDown() {
        window?.close()
        window = nil
        super.tearDown()
    }

    /// A plugin has its `test-…` commands only with this variable, and the app must not get its own test mode from it.
    /// The app reads its environment once and keeps it, so it does that first.
    func enablePluginTestCommands() {
        XCTAssertFalse(TestHooks.isActive)
        setenv("ZNOTES_TEST_SCRIPT", "none", 1)
    }

    func make(_ text: String, caret: Int = 0, ext: String = "txt", settings: AppSettings = AppSettings(), size: NSSize = NSSize(width: 600, height: 400)) {
        _ = NSApplication.shared
        doc = Document(text: text, fileURL: URL(fileURLWithPath: "/tmp/znotes-decorations.\(ext)"))
        doc.undoManager.groupsByEvent = false
        show(size: size, settings: settings, caret: caret)
    }

    func show(size: NSSize = NSSize(width: 600, height: 400), settings: AppSettings = AppSettings(), caret: Int = 0) {
        editor = doc.makeEditorIfNeeded(settings: settings)
        window?.close()
        window = DecorationTestWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        editor.willShow()
        doc.wasShown = true
        window.layoutIfNeeded()
        window.makeFirstResponder(tv)
        tv.setSelectedRange(NSRange(location: caret, length: 0))
        settle()
    }

    /// Everything scheduled so far, and what it schedules, is done and drawn.
    func settle() {
        for _ in 0..<3 {
            var done = false
            DispatchQueue.main.async { done = true }
            let deadline = Date().addingTimeInterval(10)
            while !done, Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            XCTAssertTrue(done, "the main queue does not run: an async test?")
            window.layoutIfNeeded() // macOS 15 does not do it in `displayIfNeeded` for a window that was never shown
            window.displayIfNeeded()
        }
    }

    func grouped(_ body: () -> Void) {
        doc.undoManager.beginUndoGrouping()
        body()
        doc.undoManager.endUndoGrouping()
    }

    func type(_ s: String) {
        grouped { tv.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        settle()
    }

    func select(_ location: Int, _ length: Int = 0) {
        tv.setSelectedRange(NSRange(location: location, length: length))
        settle()
    }

    func press(_ selector: Selector) {
        tv.doCommand(by: selector)
        settle()
    }

    // MARK: Decorations

    /// The n-th `part` of the text.
    func range(_ part: String, _ n: Int = 0, file: StaticString = #filePath, line: UInt = #line) -> NSRange {
        var from = 0, r = NSRange(location: NSNotFound, length: 0)
        for _ in 0...n {
            r = tv.text.range(of: part, options: .literal, range: NSRange(location: from, length: tv.text.length - from))
            guard r.location != NSNotFound else { XCTFail("no \(part)", file: file, line: line); return NSRange() }
            from = NSMaxRange(r)
        }
        return r
    }

    func set(_ decorations: [Decoration], layer: UInt32 = 0, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNoThrow(try doc.pluginSetDecorations(decorations, layer: .init(plugin: "test", layer: layer), revision: doc.revision),
                         file: file, line: line)
        settle()
    }

    func widget(id: UInt64 = 1, _ kind: Decoration.WidgetKind, _ r: NSRange, height: Float = 0, width: Float = 0,
                reveal: Decoration.Reveal = .never) -> Decoration {
        var d = Decoration(id: id, .widget, r, reveal: reveal)
        d.widgetKind = kind
        d.widgetHeight = height
        d.widgetWidth = width
        return d
    }

    // MARK: What is on the screen

    /// The paragraph TextKit draws for the line with `location`, and where it starts.
    func paragraph(at location: Int) -> (text: NSAttributedString, look: ParagraphLook?, start: Int)? {
        let start = editor.lineIndex.start(ofLine: editor.lineIndex.line(at: location))
        guard let tlm = tv.textLayoutManager, let at = tlm.location(tlm.documentRange.location, offsetBy: start),
              let p = tlm.textLayoutFragment(for: at)?.textElement as? NSTextParagraph else { return nil }
        return (p.attributedString, (p as? ColoredParagraph)?.look, start)
    }

    func attribute<T>(_ key: NSAttributedString.Key, at location: Int, as: T.Type = T.self) -> T? {
        guard let p = paragraph(at: location) else { return nil }
        return p.text.attribute(key, at: location - p.start, effectiveRange: nil) as? T
    }

    /// The character takes no place, or is behind a widget.
    func isHidden(_ location: Int) -> Bool {
        guard let p = paragraph(at: location) else { return false }
        return p.look?.hidden.contains { NSLocationInRange(location - p.start, $0) } == true
    }

    /// The text without what is hidden; a widget is "▢".
    var shownText: String {
        let out = NSMutableString()
        for l in 0..<editor.lineIndex.lineCount {
            let start = editor.lineIndex.start(ofLine: l)
            guard start < tv.text.length, let p = paragraph(at: start) else { continue }
            for i in 0..<p.text.length {
                if p.look?.widgets.contains(where: { $0.at == i }) == true { out.append("▢") }
                else if !isHidden(start + i) { out.append((p.text.string as NSString).substring(with: NSRange(location: i, length: 1))) }
            }
        }
        return out as String
    }

    /// Distance from the top of the screen to the line, in points.
    func y(ofLine line: Int, file: StaticString = #filePath, _ at: UInt = #line) -> CGFloat {
        let start = editor.lineIndex.start(ofLine: line)
        guard let row = tv.drawnRows.first(where: { $0.range.location == start }) else { XCTFail("line \(line) is not on the screen", file: file, line: at); return 0 }
        return row.minY - tv.visibleRect.minY
    }

    // MARK: Mouse

    func mouse(_ type: NSEvent.EventType, _ p: NSPoint, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: tv.convert(p, to: nil), modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    /// Presses at the first point, drags through the others and releases at the last one. In the coordinates of the text view.
    func drag(_ points: [NSPoint], clicks: Int = 1, flags: NSEvent.ModifierFlags = []) {
        window.events = points.dropFirst().map { mouse(.leftMouseDragged, $0, clicks: clicks, flags: flags) } + [mouse(.leftMouseUp, points.last!, clicks: clicks, flags: flags)]
        tv.mouseDown(with: mouse(.leftMouseDown, points[0], clicks: clicks, flags: flags))
        window.events = []
        settle()
    }

    /// Next to the left edge of the character.
    /// Where the glyph at `location` starts. The caret before it may be a little to the left, in what is added to a space.
    func left(of location: Int) -> CGFloat {
        guard !isHidden(location), let p = paragraph(at: location) else { return point(location, dx: 0).x }
        let glyph = p.text.attributedSubstring(from: NSRange(location: location - p.start, length: 1))
        return point(location + 1, dx: 0).x - CTLineGetTypographicBounds(CTLineCreateWithAttributedString(glyph), nil, nil, nil)
    }

    func point(_ location: Int, dx: CGFloat = 1, file: StaticString = #filePath, line: UInt = #line) -> NSPoint {
        guard let r = tv.caretRect(at: location) else { XCTFail("no place", file: file, line: line); return .zero }
        return NSPoint(x: r.minX + dx, y: r.midY)
    }
}

/// What the text view draws now.
struct Picture {
    let bitmap: NSBitmapImageRep
    private let view: NSTextView, clip: NSClipView

    /// `scale`: pixels in a point, those of the screen without it.
    init(_ view: NSTextView, scale: Int? = nil) {
        self.view = view
        clip = view.enclosingScrollView!.contentView
        if let scale {
            let size = clip.bounds.size
            bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            bitmap.size = size
        } else { bitmap = clip.bitmapImageRepForCachingDisplay(in: clip.bounds)! }
        clip.cacheDisplay(in: clip.bounds, to: bitmap)
    }

    /// In the coordinates of the text view.
    func color(_ x: CGFloat, _ y: CGFloat) -> NSColor {
        let p = clip.convert(NSPoint(x: x, y: y), from: view), scale = CGFloat(bitmap.pixelsWide) / clip.bounds.width
        return bitmap.colorAt(x: Int((p.x - clip.bounds.minX) * scale), y: Int((p.y - clip.bounds.minY) * scale))!.usingColorSpace(.deviceRGB)!
    }
}
