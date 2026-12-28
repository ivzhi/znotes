import AppKit
import XCTest
import ZNotesCore

@testable import ZNotesApp

/// Unfinished input (⌥E, an input method) while the find bar searches in the background. The tests are not `async`:
/// keys do not come inside a task.
@MainActor
final class FindBarInputTests: XCTestCase {
    private var windows: [NSWindow] = []
    /// Editors keep an unowned reference to their document.
    private var documents: [Document] = []

    override func setUp() async throws { _ = NSApplication.shared }

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
        documents = []
    }

    private static let text = "ab ab ab END"
    private static let none = NSRange(location: NSNotFound, length: 0)

    /// As in a window: the bar counts again when the document reports a change.
    private func make(_ text: String, find pattern: String, replacement: String) -> (ZTextView, FindBar) {
        let document = Document(text: text)
        document.undoManager.groupsByEvent = false
        let editor = document.makeEditorIfNeeded(settings: AppSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        windows.append(window)
        documents.append(document)
        let bar = FindBar(frame: .zero)
        bar.editor = editor
        bar.show(replace: true)
        bar.findField.stringValue = pattern
        bar.replaceField.stringValue = replacement
        bar.skipsInPlaceSearch = true
        document.onChange = { [weak bar] _ in bar?.refresh() }
        document.undoManager.beginUndoGrouping()
        return (editor.textView, bar)
    }

    private func compose(_ string: String, in view: ZTextView) {
        view.setMarkedText(string, selectedRange: NSRange(location: string.utf16.count, length: 0), replacementRange: Self.none)
    }

    private func finish(_ task: Task<Void, Never>?, _ note: String, line: UInt) {
        guard let task else { return XCTFail(note, line: line) }
        let finished = expectation(description: note)
        Task {
            await task.value
            finished.fulfill()
        }
        // Only against a search that never ends: the wait is over as soon as the search is.
        wait(for: [finished], timeout: 60)
    }

    /// The counter once the counting that the last change has started is over. No clock: a count in the background takes
    /// several turns of a busy machine, and the next input would cancel it. A change that starts no counting fails at once.
    private func assertStatus(_ expected: String, _ bar: FindBar, _ note: String, line: UInt) {
        finish(Task {
            while bar.isCounting {
                await bar.pendingSearch?.value
                await Task.yield()
            }
        }, note, line: line)
        XCTAssertEqual(bar.statusText, expected, note, line: line)
    }

    /// Starts both replacements at `selection`, after the unfinished input `before`, and does `input` while they search.
    private func checkInput(_ note: String, selection: NSRange, before: String? = nil, _ expected: String,
                            isComposing: Bool = false, count: String, line: UInt = #line, input: (ZTextView) -> Void) {
        let commands: [(String, (FindBar) -> Task<Void, Never>?)] = [
            ("all", { $0.startReplaceAll() }), ("one", { $0.replaceCurrent() }),
        ]
        for (name, run) in commands {
            let note = "\(name), \(note)"
            let (view, bar) = make(Self.text, find: "a", replacement: "aa")
            view.setSelectedRange(selection)
            if let before {
                compose(before, in: view)
                XCTAssertTrue(view.hasMarkedText(), note, line: line)
            }
            let task = run(bar)
            // The main thread is busy until `finish`: the input always comes before the result.
            input(view)
            finish(task, note, line: line)
            XCTAssertEqual(view.string, expected, note, line: line)
            XCTAssertEqual(view.hasMarkedText(), isComposing, note, line: line)
            XCTAssertEqual(bar.lastMessage, L("Текст изменился во время поиска. Ничего не заменено.",
                                              "The text changed during the search. Nothing was replaced."), note, line: line)
            XCTAssertFalse(bar.isReplacing, note, line: line)
            assertStatus(count, bar, note, line: line)
        }
    }

    func testInputStartedDuringAReplacement() {
        let start = NSRange(location: 0, length: 0)
        checkInput("started", selection: start, "´" + Self.text, isComposing: true, count: "3") { compose("´", in: $0) }
        // The input took the place of the selection, and nothing is unfinished any more.
        checkInput("cancelled", selection: NSRange(location: 0, length: 3), "ab ab END", count: "2") {
            compose("´", in: $0)
            compose("", in: $0)
        }
    }

    func testInputEndedDuringAReplacement() {
        let start = NSRange(location: 0, length: 0)
        checkInput("committed", selection: start, before: "´", "á" + Self.text, count: "3") {
            $0.insertText("á", replacementRange: Self.none)
        }
        checkInput("cancelled", selection: start, before: "aa", Self.text, count: "3") { compose("", in: $0) }
        checkInput("cancelled with an empty text", selection: start, before: "aa", Self.text, count: "3") {
            $0.insertText("", replacementRange: Self.none)
        }
        checkInput("still going on", selection: start, before: "aa", "aa" + Self.text, isComposing: true, count: "5") { _ in }
    }

    /// The counter follows the unfinished input, also when its end is not reported as a change of the document.
    func testCountFollowsTheInput() {
        for background in [false, true] {
            let note = "background: \(background)"
            let (view, bar) = make(Self.text, find: "a", replacement: "aa")
            bar.skipsInPlaceSearch = background
            view.setSelectedRange(NSRange(location: 0, length: 0))
            bar.refresh()
            assertStatus("3", bar, note, line: #line)
            compose("aa", in: view)
            assertStatus("5", bar, note, line: #line)
            compose("", in: view)
            assertStatus("3", bar, note, line: #line)
            compose("a", in: view)
            assertStatus("4", bar, note, line: #line)
            view.insertText("aaa", replacementRange: Self.none)
            assertStatus("6", bar, note, line: #line)
        }
    }

    /// A jump found in the text before the input would select other characters.
    func testJumpIsDroppedAfterInput() {
        let (view, bar) = make(Self.text, find: "END", replacement: "x")
        view.setSelectedRange(NSRange(location: 0, length: 3))
        let origin = NSRange(location: 0, length: 0)
        compose("´", in: view)
        compose("", in: view)
        view.setSelectedRange(origin)
        let task = bar.find(forward: true)
        compose("´", in: view)
        compose("", in: view)
        compose("´", in: view)
        view.setSelectedRange(origin)
        finish(task, "jump", line: #line)
        XCTAssertEqual(view.selectedRange(), origin)
    }
}
