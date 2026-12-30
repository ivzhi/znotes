import AppKit
import XCTest
import ZNotesPluginABI
@testable import ZNotesApp
@testable import ZNotesCore
@testable import ZNotesPlugins

/// The commands of the toolbox in a document that is too long to be read and parsed while the user waits.
final class MarkdownToolboxBigTests: MarkdownEditorTestCase {
    /// `modes::BIG` of the plugin, in UTF-16 units.
    private let big = 2_000_000
    private var message: String {
        L("Документ больше 2 млн символов: команда не выполнена", "Over 2 million characters: nothing was changed")
    }

    /// A table, a word and filler, `length` units in all.
    private func text(_ length: Int) -> String {
        let head = "| a |\n| - |\n| b |\n\nword\n\n"
        let line = String(repeating: "x", count: 99) + "\n"
        let rest = length - head.utf16.count
        return head + String(repeating: line, count: rest / 100) + String(repeating: "y", count: rest % 100)
    }

    /// Opens the text as `open` does, but in the source mode: there is no WYSIWYG for a long one.
    private func openSource(_ text: String) throws {
        try open("", caret: 0)
        run("mode-source")
        replaceAll(text)
    }

    private func replaceAll(_ text: String) {
        type(text, over: NSRange(location: 0, length: (tv.string as NSString).length))
        doc.undoManager.removeAllActions()
    }

    private func type(_ text: String, over range: NSRange) {
        doc.undoManager.beginUndoGrouping()
        tv.insertText(text, replacementRange: range)
        doc.undoManager.endUndoGrouping()
        settle()
    }

    /// By UTF-16 units. `==` of two Swift strings normalizes all of them first, which took almost all the time of the test.
    private func isText(_ text: String) -> Bool { (tv.string as NSString).isEqual(to: text) }

    private func selectWord() { select((tv.string as NSString).range(of: "word").location, 4) }

    private var note: String? { runtime.toolbarItems(for: doc).first { $0.id == "note" }?.title }

    private func formIsOpen() throws -> Bool {
        let file = support.appendingPathComponent("form.json")
        run("test-form-state:" + file.path)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        return try XCTUnwrap(json["open"] as? Bool)
    }

    /// Every command of the toolbox: all but those of the modes and the preview.
    private func commands() -> [String] {
        let other = ["mode-source", "mode-split", "mode-wysiwyg", "mode-next", "refresh", "stop", "load-images", "open-link", "focus-render"]
        return runtime.commands.commands(of: id).map(\.id).filter { !other.contains($0) && !$0.hasPrefix("test-") }
    }

    func testNoCommandChangesALongDocument() throws {
        try openSource(text(big + 1))
        XCTAssertEqual(try state()["big"] as? Bool, true)
        let before = tv.string
        let commands = commands()
        for expected in ["bold", "heading-2", "bulleted-list", "link", "image", "table"] {
            XCTAssertTrue(commands.contains(expected), expected)
        }
        XCTAssertGreaterThan(commands.count, 25, "with the actions of the table")
        for mode in ["mode-source", "mode-split"] {
            run(mode)
            for command in commands {
                // In the word, and in the table.
                for place in [(tv.string as NSString).range(of: "word").location, 14] {
                    select(place, 0)
                    run(command)
                    XCTAssertTrue(isText(before), "\(command), \(mode)")
                    XCTAssertFalse(doc.undoManager.canUndo, "\(command), \(mode)")
                    XCTAssertFalse(try formIsOpen(), "\(command), \(mode)")
                }
            }
            XCTAssertEqual(note, message, mode)
        }
    }

    func testCommandsWorkUpToTheLimit() throws {
        try openSource(text(big))
        XCTAssertEqual(try state()["big"] as? Bool, false)
        selectWord()
        run("bold")
        XCTAssertTrue(tv.string.contains("**word**"))
        XCTAssertNil(note)
        replaceAll(text(big))
        selectWord()
        run("link")
        XCTAssertTrue(try formIsOpen())
        run("test-form-press:1")
    }

    /// The window of a link was opened in a short document, which is long by the time of the answer.
    func testAnswerOfAWindowInADocumentThatHasGrown() throws {
        try openSource(text(100))
        selectWord()
        run("link")
        XCTAssertTrue(try formIsOpen())
        type(String(repeating: "z", count: big), over: NSRange(location: (tv.string as NSString).length, length: 0))
        let before = tv.string
        run("test-form:word\nhttp://a.example")
        run("test-form-press:0")
        XCTAssertTrue(isText(before))
        XCTAssertEqual(note, message)
    }
}
