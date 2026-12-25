import AppKit
import XCTest
import ZNotesCore

@testable import ZNotesApp

final class TextCommandTests: XCTestCase {
    @MainActor
    private func withEditor(_ text: String, test: (Document, ZTextView) async throws -> Void) async rethrows {
        _ = NSApplication.shared
        let document = Document(text: text)
        document.undoManager.groupsByEvent = false
        let editor = document.makeEditorIfNeeded(settings: AppSettings())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        defer { window.close() }
        try await test(document, editor.textView)
    }

    @MainActor
    func testRepeatedCommandsAndEmptyRanges() async {
        await withEditor("") { document, view in
            await view.transformSelection(.encodeURL, runner: .shared(for: document)).value
            XCTAssertFalse(document.isDirty)
            XCTAssertFalse(document.undoManager.canUndo)
        }
        await withEditor("a b") { document, view in
            view.addCaret(at: 2)
            let first = view.transformSelection(.encodeBase64, runner: .shared(for: document))
            let second = view.transformSelection(.encodeURL, runner: .shared(for: document))
            await first.value
            await second.value
            XCTAssertEqual(view.string, "a%20b")
            document.undoManager.undo()
            XCTAssertEqual(view.string, "a b")
        }
    }

    /// The bytes of the text are encoded, with the breaks it has.
    @MainActor
    func testEncodedLineEndings() async {
        for (transform, result) in [(TextTransform.encodeBase64, "YQ0KYg=="), (.encodeURL, "a%0D%0Ab")] {
            await withEditor("a\r\nb") { document, view in
                await view.transformSelection(transform, runner: TextCommandRunner(document: document)).value
                XCTAssertEqual(view.string, result)
                document.undoManager.undo()
                XCTAssertEqual(view.string.debugDescription, "a\r\nb".debugDescription)
            }
        }
    }

    @MainActor
    func testDecodedLineEndings() async {
        for (transform, input) in [
            (TextTransform.decodeBase64, "YQ0KYg1j"),
            (.decodeURL, "a%0D%0Ab%0Dc"),
            (.decodeUnicode, #"a\u000d\u000ab\u000dc"#),
        ] {
            await withEditor(input) { document, view in
                await view.transformSelection(transform, runner: TextCommandRunner(document: document)).value
                XCTAssertEqual(view.string, "a\r\nb\rc", "decoded text keeps its breaks")
                XCTAssertEqual(view.lineIndex.lineCount, 3)
                document.undoManager.undo()
                XCTAssertEqual(view.string, input)
            }
        }
    }

    @MainActor
    func testSelectionWholeDocumentAndUndo() async {
        await withEditor("😀 a b") { document, view in
            let runner = TextCommandRunner(document: document)
            view.setSelectedRange(NSRange(location: 3, length: 3))
            await view.transformSelection(.encodeURL, runner: runner).value
            XCTAssertEqual(view.string, "😀 a%20b")
            XCTAssertTrue(document.isDirty)
            document.undoManager.undo()
            XCTAssertEqual(view.string, "😀 a b")
            view.setSelectedRange(NSRange(location: 2, length: 0))
            await view.transformSelection(.encodeURL, runner: runner).value
            XCTAssertEqual(view.string, "%F0%9F%98%80%20a%20b")
            document.undoManager.undo()
            XCTAssertEqual(view.string, "😀 a b")
        }
    }

    @MainActor
    func testInvalidSelectionReportsError() async {
        await withEditor("a%%%b") { document, view in
            var message = ""
            let runner = TextCommandRunner(document: document, report: { _, text in message = text })
            view.setSelectedRange(NSRange(location: 1, length: 3))
            await view.transformSelection(.decodeBase64, runner: runner).value
            XCTAssertTrue(message.contains("Base64"))
            XCTAssertEqual(view.string, "a%%%b")
            XCTAssertFalse(document.isDirty)
        }
    }

    @MainActor
    func testBackgroundProgressAndCancel() async throws {
        try await withEditor("old") { document, view in
            let runner = TextCommandRunner(document: document)
            let gate = DispatchSemaphore(value: 0)
            let task = runner.run(
                ranges: [NSRange(location: 0, length: 3)], actionName: "Test",
                work: { input in
                    XCTAssertFalse(Thread.isMainThread)
                    XCTAssertEqual(input, "old")
                    XCTAssertEqual(gate.wait(timeout: .now() + 5), .success)
                    return "new"
                }, failure: { _ in "error" }
            )
            let deadline = ContinuousClock.now + .seconds(3)
            var stack: NSStackView?
            repeat {
                try await Task.sleep(for: .milliseconds(20))
                stack = view.enclosingScrollView?.subviews.compactMap { $0 as? NSStackView }.first
            } while stack == nil && ContinuousClock.now < deadline
            let button = try XCTUnwrap(stack?.views.compactMap { $0 as? NSButton }.first)
            XCTAssertEqual(button.keyEquivalent, ".")
            XCTAssertEqual(button.keyEquivalentModifierMask, [.command])
            button.performClick(nil)
            gate.signal()
            await task.value
            XCTAssertNil(stack?.superview)
            XCTAssertEqual(view.string, "old")
        }
    }

    @MainActor
    func testStaleResultIsReported() async {
        await withEditor("old") { document, view in
            var message = ""
            let runner = TextCommandRunner(document: document, report: { _, text in message = text })
            let task = view.transformSelection(.encodeBase64, runner: runner)
            view.apply([TextEdit(NSRange(location: 0, length: 3), "edited")])
            await task.value
            XCTAssertEqual(view.string, "edited")
            XCTAssertFalse(message.isEmpty)
        }
    }

    /// A result in one long line replaces the text at once, without a question; one undo returns the original.
    @MainActor
    func testLongBase64ReplacesWithoutAQuestion() async {
        for size in [200_000, 2_000_000] {
            let source = String(repeating: String(repeating: "a", count: 74) + "\n", count: size / 100)
            let expected = Data(source.utf8).base64EncodedString()
            XCTAssertEqual(expected.count, size)
            await withEditor(source) { document, view in
                let runner = TextCommandRunner(document: document, report: { _, text in XCTFail(text) })
                await view.transformSelection(.encodeBase64, runner: runner).value
                XCTAssertNil(view.window?.attachedSheet)
                XCTAssertTrue(view.string == expected) // no diff of millions of characters in the log
                document.undoManager.undo()
                XCTAssertTrue(view.string == source)
                XCTAssertFalse(document.undoManager.canUndo)
            }
        }
    }
}
