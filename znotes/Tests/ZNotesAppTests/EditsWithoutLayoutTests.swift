import AppKit
import XCTest
@testable import ZNotesApp
@testable import ZNotesCore

/// Edits that follow each other with no layout pass between them. TextKit asks `ZSoftTextStorage` for the text of a
/// paragraph that the edit has just removed; that must not raise `NSRangeException`.
final class EditsWithoutLayoutTests: XCTestCase {
    private struct Edit {
        let location: Int, length: Int, text: String
        init(_ location: Int, _ length: Int, _ text: String) { (self.location, self.length, self.text) = (location, length, text) }
    }

    private func withEditor(_ text: String, _ body: (ZTextView) -> Void) {
        _ = NSApplication.shared
        autoreleasepool {
            let doc = Document(text: text, untitledNumber: 1, lineEnding: .lf)
            let editor = doc.makeEditorIfNeeded(settings: AppSettings())
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            editor.scrollView.frame = window.contentView!.bounds
            window.contentView!.addSubview(editor.scrollView)
            window.makeFirstResponder(editor.textView)
            window.layoutIfNeeded()
            editor.textView.layoutViewport()
            body(editor.textView)
            window.close()
        }
    }

    /// An empty text is a Backspace.
    private func perform(_ edit: Edit, in tv: ZTextView) {
        tv.setSelectedRange(NSRange(location: edit.location, length: edit.length))
        if edit.text.isEmpty { tv.deleteBackward(nil) } else { tv.insertText(edit.text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
    }

    /// The last paragraph moves (an edit above it) and is removed before it is laid out again.
    func testRemovingAMovedLastParagraph() {
        withEditor("a\nb\nc\n") { tv in
            for edit in [Edit(0, 3, ""), Edit(3, 0, "\nz"), Edit(0, 2, ""), Edit(3, 0, "")] { perform(edit, in: tv) }
            XCTAssertEqual(tv.text as String, "\n\n")
            tv.layoutViewport()
            tv.undoManager?.undo()
            tv.layoutViewport()
            perform(Edit(0, tv.text.length, "ok"), in: tv)
            XCTAssertEqual(tv.text as String, "ok")
        }
    }

    /// Many short texts, the same ones in every run.
    func testManyEditsWithoutLayout() {
        struct Random: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }
        var random = Random(state: 4) // raised the exception before the fix
        let pieces = ["", "\n", "x", "\nz"]
        withEditor("a\nb\nc\nd\n\n\n") { tv in
            let model = NSMutableString(string: tv.text)
            for _ in 0..<1500 {
                let location = Int.random(in: 0...model.length, using: &random)
                let length = Int.random(in: 0...min(3, model.length - location), using: &random)
                // The text stays short: the end of it is where the removed paragraphs are.
                let piece = model.length > 6 ? "" : pieces.randomElement(using: &random)!
                perform(Edit(location, length, piece), in: tv)
                var replaced = NSRange(location: location, length: length)
                if piece.isEmpty, length == 0, location > 0 { replaced = NSRange(location: location - 1, length: 1) }
                model.replaceCharacters(in: replaced, with: piece)
                guard tv.text.isEqual(to: model as String) else { return XCTFail("\(tv.text) instead of \(model)") }
            }
        }
    }
}
