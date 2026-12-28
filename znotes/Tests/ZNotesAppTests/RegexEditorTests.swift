import AppKit
import XCTest
import ZNotesCore

@testable import ZNotesApp

/// The regex editor window and the find bar's time limits, driven without launching the app.
@MainActor
final class RegexEditorTests: XCTestCase {
    private var root: URL!
    private var windows: [NSWindow] = []
    /// Editors keep an unowned reference to their document.
    private var documents: [Document] = []

    override func setUp() async throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent("znotes-regex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows = []
        documents = []
        try? FileManager.default.removeItem(at: root)
    }

    private func makeWindow(_ state: RegexEditorState = RegexEditorState()) -> RegexWindowController {
        let wc = RegexWindowController(stateURL: root.appendingPathComponent("regex-editor.json"))
        wc.apply(state)
        if let w = wc.window { windows.append(w) }
        return wc
    }

    private func state(_ pattern: String, _ text: String, replacement: String = "", flags: RegexFlags = [.multiline]) -> RegexEditorState {
        var s = RegexEditorState()
        s.pattern = pattern
        s.testText = text
        s.replacement = replacement
        s.ignoreCase = flags.contains(.ignoreCase)
        s.multiline = flags.contains(.multiline)
        s.dotAll = flags.contains(.dotAll)
        s.extended = flags.contains(.extended)
        return s
    }

    private func evaluate(_ wc: RegexWindowController) async {
        await wc.evaluateNow().value
    }

    private func makeEditor(_ text: String) -> (Document, EditorController) {
        let doc = Document(text: text)
        doc.undoManager.groupsByEvent = false
        let editor = doc.makeEditorIfNeeded(settings: AppSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = editor.scrollView
        window.layoutIfNeeded()
        windows.append(window)
        documents.append(doc)
        return (doc, editor)
    }

    private func makeBar(_ editor: EditorController, pattern: String, replacement: String = "", regex: Bool = true) -> FindBar {
        let bar = FindBar(frame: .zero)
        bar.editor = editor
        bar.show(replace: !replacement.isEmpty)
        bar.findField.stringValue = pattern
        bar.replaceField.stringValue = replacement
        bar.regexBox.state = regex ? .on : .off
        return bar
    }

    /// Runs the main loop until `condition` holds or `timeout` passes.
    private func spin(until timeout: TimeInterval, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    // MARK: Menu

    /// FR-27: Search › Regular Expression Editor with ⌃⌘R, a shortcut no other command uses.
    func testMenuItemAndUniqueShortcut() throws {
        let search = MenuBuilder.searchMenu()
        let item = try XCTUnwrap(search.items.first { $0.action == #selector(MainWindowController.showRegexEditor(_:)) })
        XCTAssertEqual(item.keyEquivalent, "r")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.control, .command])
        func all(_ m: NSMenu) -> [NSMenuItem] { m.items.flatMap { [$0] + ($0.submenu.map(all) ?? []) } }
        let same = MenuBuilder.inWindowMenus(recentMenuDelegate: nil).flatMap(all).filter {
            $0.keyEquivalent == "r" && $0.keyEquivalentModifierMask == [.control, .command]
        }
        XCTAssertEqual(same.count, 1)
    }

    // MARK: Window

    /// AC-20 in the window: table rows with groups, total, preview.
    func testMatchesGroupsAndPreview() async {
        let wc = makeWindow(state(#"(\w+)=(\w+)"#, "a=1 b=2", replacement: "$2=$1"))
        await evaluate(wc)
        XCTAssertEqual(wc.table.numberOfRows, 2)
        XCTAssertEqual(wc.table.numberOfColumns, 5, "#, position, match and two groups")
        XCTAssertEqual(wc.cellText(row: 1, column: "text"), "«b=2»")
        XCTAssertEqual(wc.cellText(row: 1, column: "g2"), "«2»")
        XCTAssertEqual(wc.previewView.string, "1=a 2=b", "FR-31")
        XCTAssertEqual(wc.statusLabel.stringValue, L("Совпадений: 2", "Matches: 2"))
    }

    /// FR-28: named and non-participating groups, empty matches in the table.
    func testNamedGroupsAndEmptyMatchesInTable() async {
        let wc = makeWindow(state(#"(?<key>\w)=(\d)?|(?=z)"#, "a= z"))
        await evaluate(wc)
        XCTAssertEqual(wc.table.tableColumns.map(\.title).suffix(2), ["1 ‹key›", L("Группа 2", "Group 2")])
        XCTAssertEqual(wc.cellText(row: 0, column: "g2"), L("— не участвовала", "— not matched"))
        XCTAssertEqual(wc.table.numberOfRows, 2)
        XCTAssertEqual(wc.cellText(row: 1, column: "text"), L("∅ пусто", "∅ empty"))
    }

    /// AC-21: an unclosed parenthesis is named; the window keeps working.
    func testInvalidPatternShowsReason() async {
        let wc = makeWindow(state("(a", "aaa"))
        await evaluate(wc)
        guard case .invalid(let d?) = wc.evaluation else { return XCTFail("expected a diagnostic") }
        XCTAssertEqual(d.problem, .unclosedGroup)
        XCTAssertEqual(wc.statusLabel.stringValue, RegexWindowController.message(for: d))
        XCTAssertTrue(wc.statusLabel.stringValue.hasPrefix("⚠︎"), "not only colour (NFR-5)")
        XCTAssertEqual(wc.table.numberOfRows, 0)
        wc.patternField.stringValue = "(a)"
        await evaluate(wc)
        XCTAssertEqual(wc.table.numberOfRows, 3)
    }

    func testEveryProblemHasItsOwnMessage() {
        let problems: [RegexProblem] = [.unclosedGroup, .unclosedClass, .unmatchedClosingParen, .nothingToRepeat, .missingGroup]
        let messages = Set(problems.map {
            RegexWindowController.message(for: RegexDiagnostic(problem: $0, location: 0, line: 1, column: 1))
        })
        XCTAssertEqual(messages.count, 5)
    }

    /// FR-28 clarification and AC-38: 10 000 rows, the full count, highlighting and preview over all 25 000.
    func testTableLimitWithFullCount() async throws {
        let wc = makeWindow(state("a", String(repeating: "ab ", count: 25_000), replacement: "c"))
        await evaluate(wc)
        XCTAssertEqual(wc.table.numberOfRows, 10_000)
        // The separator depends on the region of the machine: InterfaceLanguageTests check it.
        let (first, all) = (10_000.formatted(.number.locale(L10n.locale)), 25_000.formatted(.number.locale(L10n.locale)))
        XCTAssertEqual(wc.statusLabel.stringValue, L("Показаны первые \(first) из \(all)", "Showing the first \(first) of \(all)"))
        XCTAssertEqual(wc.previewView.string, String(repeating: "cb ", count: 25_000))
        let storage = try XCTUnwrap(wc.testView.textStorage)
        XCTAssertNotNil(storage.attribute(.backgroundColor, at: 3 * 24_999, effectiveRange: nil), "the last match is highlighted")
        XCTAssertNil(storage.attribute(.backgroundColor, at: 1, effectiveRange: nil))
    }

    /// FR-33 / AC-22: a catastrophic pattern does not block the window and stops after 2 s without a total.
    func testCatastrophicPatternIsInterruptedWithoutTotal() async {
        let wc = makeWindow(state("(a+)+$", String(repeating: "a", count: 40) + "b", replacement: "x"))
        let start = Date()
        let task = wc.evaluateNow()
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.1, "the main thread is free while matching")
        await task.value
        let elapsed = Date().timeIntervalSince(start)
        guard case .interrupted = wc.evaluation else { return XCTFail("expected an interruption, got \(wc.evaluation)") }
        XCTAssertGreaterThanOrEqual(elapsed, 1.9)
        XCTAssertLessThan(elapsed, 4)
        XCTAssertTrue(wc.statusLabel.stringValue.hasPrefix("⚠︎"))
        XCTAssertFalse(wc.statusLabel.stringValue.contains(L("из", "of")), "no total after an interruption")
        XCTAssertEqual(wc.previewView.string, "")
    }

    /// A newer input cancels the running evaluation.
    func testNewInputCancelsRunningEvaluation() async {
        let wc = makeWindow(state("(a+)+$", String(repeating: "a", count: 40) + "b"))
        let slow = wc.evaluateNow()
        wc.patternField.stringValue = "b"
        let start = Date()
        await wc.evaluateNow().value
        await slow.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        guard case .finished(let r) = wc.evaluation else { return XCTFail("expected a result") }
        XCTAssertEqual(r.total, 1)
    }

    /// Closing the window during a search and reopening it searches again instead of showing "Searching…" forever.
    func testReopeningAfterCloseDuringSearchEvaluatesAgain() {
        let wc = makeWindow(state("(a+)+$", String(repeating: "a", count: 40) + "b"))
        wc.showWindow(nil)
        let searching = L("Поиск…", "Searching…")
        spin(until: 1.5) { wc.statusLabel.stringValue == searching }
        XCTAssertEqual(wc.statusLabel.stringValue, searching)
        wc.window?.close()
        wc.showWindow(nil)
        spin(until: 5) { if case .interrupted = wc.evaluation { return true } else { return false } }
        guard case .interrupted = wc.evaluation else { return XCTFail("not evaluated again: \(wc.evaluation)") }
        XCTAssertNotEqual(wc.statusLabel.stringValue, searching)
    }

    /// FR-34: fields are written to regex-editor.json and read back.
    func testFieldsAreSavedAndRestored() {
        let saved = state("x(y)", "text", replacement: "$1", flags: [.ignoreCase, .dotAll, .extended])
        let wc = makeWindow(saved)
        wc.saveNow()
        let other = RegexWindowController(stateURL: wc.stateURL)
        if let w = other.window { windows.append(w) }
        XCTAssertEqual(other.state, saved)
        XCTAssertEqual(RegexEditorState.load(from: root.appendingPathComponent("missing.json")), RegexEditorState())
    }

    /// FR-32: "Use Selection" copies the editor's selection into the test text.
    func testTakeSelection() async {
        let (_, editor) = makeEditor("one two three")
        editor.textView.setSelectedRange(NSRange(location: 4, length: 3))
        let wc = makeWindow(state("o", "old"))
        wc.editorOverride = editor
        wc.takeSelection(nil)
        XCTAssertEqual(wc.testView.string, "two")
        await evaluate(wc)
        XCTAssertEqual(wc.table.numberOfRows, 1)
        editor.textView.setSelectedRange(NSRange(location: 0, length: 0))
        wc.takeSelection(nil)
        XCTAssertEqual(wc.testView.string, "two", "an empty selection leaves the test text")
    }

    /// FR-32: flags travel as an inline prefix, case as the find bar option, whole word is off.
    func testMoveToFindCarriesFlags() {
        let (_, editor) = makeEditor("x")
        let bar = FindBar(frame: .zero)
        bar.editor = editor
        bar.wordBox.state = .on
        let wc = makeWindow(state("a b # c", "", replacement: "$0!", flags: [.dotAll, .extended]))
        wc.findBarOverride = bar
        wc.moveToFind(nil)
        XCTAssertFalse(bar.isHidden)
        XCTAssertEqual(bar.findField.stringValue, "(?sx-m)a b # c")
        XCTAssertEqual(bar.replaceField.stringValue, "$0!")
        XCTAssertEqual(bar.regexBox.state, .on)
        XCTAssertEqual(bar.wordBox.state, .off)
        XCTAssertEqual(bar.caseBox.state, .on, "the editor's case-sensitive default")

        wc.apply(state("a", "", flags: [.ignoreCase, .multiline]))
        wc.moveToFind(nil)
        XCTAssertEqual(bar.findField.stringValue, "a")
        XCTAssertEqual(bar.caseBox.state, .off)
    }

    /// AC-23: with "dot matches line breaks" on, the moved search finds the same non-empty matches in the tab.
    func testMovedSearchFindsSameMatches() async throws {
        let text = "begin\nline\nend begin\nx end"
        let (_, editor) = makeEditor(text)
        let bar = FindBar(frame: .zero)
        bar.editor = editor
        let wc = makeWindow(state("begin.*?end", text, flags: [.dotAll, .multiline]))
        wc.findBarOverride = bar
        await evaluate(wc)
        guard case .finished(let r) = wc.evaluation else { return XCTFail("expected a result") }
        XCTAssertEqual(r.ranges.count, 2)
        XCTAssertGreaterThan(r.ranges[0].length, 10, "spans line breaks")
        wc.moveToFind(nil)
        let search = try XCTUnwrap(bar.makeSearch())
        XCTAssertEqual(search.matches(in: editor.textView.text), r.ranges)
        await bar.find(forward: true)?.value
        XCTAssertEqual(editor.textView.selectedRange(), r.ranges[0])
    }

    // MARK: Line breaks

    /// A regular expression may find one half of a CRLF. "Replace" changes that half and nothing else.
    func testReplaceOneHalfOfALineBreak() async throws {
        for (pattern, replacement, first, all) in [
            (#"\r"#, "", "a\nb\r\nc\n\rd", "a\nb\nc\nd"),
            (#"\n"#, "", "a\rb\r\nc\n\rd", "a\rb\rc\rd"),
            (#"\r\n"#, #"\n"#, "a\nb\r\nc\n\rd", "a\nb\nc\n\rd"),
            (#"\n"#, "|", "a\r|b\r\nc\n\rd", "a\r|b\r|c|\rd"),
        ] {
            let text = "a\r\nb\r\nc\n\rd", note = "\(pattern) → \(replacement)"
            let (doc, editor) = makeEditor(text), tv = editor.textView
            let bar = makeBar(editor, pattern: pattern, replacement: replacement.isEmpty ? "x" : replacement)
            bar.replaceField.stringValue = replacement
            await bar.find(forward: true)?.value
            XCTAssertEqual(tv.selectedRange(), NSRange(location: pattern == #"\n"# ? 2 : 1, length: pattern == #"\r\n"# ? 2 : 1), note)
            doc.undoManager.beginUndoGrouping()
            await bar.replaceCurrent()?.value
            doc.undoManager.endUndoGrouping()
            XCTAssertEqual((tv.text as String).debugDescription, first.debugDescription, note)
            doc.undoManager.undo()
            XCTAssertEqual((tv.text as String).debugDescription, text.debugDescription, note)
            doc.undoManager.beginUndoGrouping()
            await bar.startReplaceAll()?.value
            doc.undoManager.endUndoGrouping()
            XCTAssertEqual((tv.text as String).debugDescription, all.debugDescription, note)
        }
    }

    /// A selection with any line break is where to search, not what to search for.
    func testSelectedLinesBecomeTheScopeOfTheSearch() {
        for (text, multiLine) in [("a\rb", true), ("a\r\nb", true), ("a\nb", true), ("a b", false)] {
            let (_, editor) = makeEditor(text)
            editor.textView.setSelectedRange(NSRange(location: 0, length: (text as NSString).length))
            let bar = FindBar(frame: .zero)
            bar.isHidden = true
            bar.editor = editor
            bar.findField.stringValue = "old"
            bar.show(replace: false)
            XCTAssertEqual(bar.findField.stringValue, multiLine ? "old" : text, text.debugDescription)
        }
    }

    // MARK: Find bar limits

    private let catastrophic = String(repeating: "a", count: 40) + "b"

    /// The find bar's search of `(a+)+$` stops after 2 s and the window answers meanwhile.
    func testFindBarNavigationStopsAfterLimit() async throws {
        let (_, editor) = makeEditor(catastrophic)
        let bar = makeBar(editor, pattern: "(a+)+$")
        let caret = editor.textView.selectedRange()
        let limit = FindBar.timeLimit(textLength: editor.textView.text.length)
        XCTAssertEqual(limit, 2)
        let start = Date()
        let task = try XCTUnwrap(bar.find(forward: true), "too slow in place: goes to the background")
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2, "the main thread is not blocked")
        await task.value
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), limit - 0.1)
        XCTAssertLessThan(Date().timeIntervalSince(start), limit + 1.5)
        XCTAssertTrue(bar.isTooSlow)
        XCTAssertEqual(bar.statusText, L("⚠︎ поиск слишком долгий", "⚠︎ search too slow"))
        XCTAssertEqual(editor.textView.selectedRange(), caret)
    }

    /// Highlighting the visible text hits its 100 ms limit once; until the pattern changes, refreshes do not search.
    func testHighlightLimitTripsOnceUntilPatternChanges() {
        let (doc, editor) = makeEditor(catastrophic)
        let bar = makeBar(editor, pattern: "(a+)+$")
        bar.refresh()
        let start = Date()
        spin(until: 5) { bar.isTooSlow }
        XCTAssertTrue(bar.isTooSlow)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "the highlight limit, not the count's")
        XCTAssertNil(editor.searchHighlight)
        XCTAssertTrue(bar.statusTip?.contains(L("0,1 с", "0.1 s")) == true, "names the limit that was hit")

        // Typing with the bar open: refreshes neither highlight nor count.
        doc.undoManager.beginUndoGrouping()
        editor.textView.insertText("a", replacementRange: NSRange(location: 0, length: 0))
        doc.undoManager.endUndoGrouping()
        let again = Date()
        bar.refresh()
        spin(until: 0.3) { false }
        XCTAssertNil(editor.searchHighlight)
        XCTAssertLessThan(Date().timeIntervalSince(again), 0.6)

        // A new pattern searches again.
        bar.findField.stringValue = "b"
        bar.refresh()
        let counted = expectation(description: "the count is over")
        Task {
            while bar.isCounting {
                await bar.pendingSearch?.value
                await Task.yield()
            }
            counted.fulfill()
        }
        // Only against a count that never ends: the wait is over as soon as the count is.
        wait(for: [counted], timeout: 60)
        XCTAssertFalse(bar.isTooSlow)
        XCTAssertNotNil(editor.searchHighlight)
        XCTAssertEqual(bar.statusText, "1")
    }

    /// Replace All under the time limit changes nothing and says why.
    func testReplaceAllHittingLimitChangesNothing() async throws {
        let (doc, editor) = makeEditor(catastrophic)
        let bar = makeBar(editor, pattern: "(a+)+$", replacement: "x")
        let task = try XCTUnwrap(bar.startReplaceAll())
        await task.value
        XCTAssertEqual(editor.textView.string, catastrophic)
        XCTAssertFalse(doc.undoManager.canUndo)
        XCTAssertEqual(bar.lastMessage, L("Поиск прерван: за 2 с не нашлось новых совпадений. Ничего не заменено.",
                                          "The search was stopped: no new matches in 2 s. Nothing was replaced."))
        XCTAssertTrue(bar.statusTip?.contains(L("за 2 с", "in 2 s")) == true, "names the limit that was hit")
        XCTAssertFalse(bar.isReplacing)
    }

    /// The limit is for regex only, and grows with the text: a plain Replace All always finishes.
    func testOnlyRegexSearchHasTimeLimit() async throws {
        XCTAssertEqual(FindBar.timeLimit(textLength: 48_000_000), 12)
        let big = String(repeating: "ab, ", count: 1_000_000)
        let (_, editor) = makeEditor(big)
        let plain = makeBar(editor, pattern: ",", replacement: ";", regex: false)
        plain.timeLimitOverride = 0
        let task = try XCTUnwrap(plain.startReplaceAll(), "goes to the background")
        XCTAssertTrue(plain.isReplacing)
        XCTAssertEqual(plain.statusText, L("замена…", "replacing…"))
        plain.refresh()
        spin(until: 0.05) { false }
        if plain.isReplacing { XCTAssertEqual(plain.statusText, L("замена…", "replacing…"), "a refresh keeps it") }
        await task.value
        XCTAssertNil(plain.lastMessage)
        XCTAssertTrue(editor.textView.string == String(repeating: "ab; ", count: 1_000_000))

        let regex = makeBar(editor, pattern: #"\w+="#, replacement: "x")
        regex.timeLimitOverride = 0
        await (try XCTUnwrap(regex.startReplaceAll())).value
        XCTAssertNotNil(regex.lastMessage, "the same limit stops a regex")
        XCTAssertTrue(regex.isTooSlow)
    }

    /// Changing the request or closing the bar ends the background search itself, not only its result.
    func testRequestChangeAndCloseStopTheSearch() async throws {
        let changes: [(String, (FindBar) -> Void)] = [
            ("replacement", { $0.replaceField.stringValue = "Y"; $0.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: $0.replaceField)) }),
            ("option", { $0.caseBox.performClick(nil) }),
            ("closed", { $0.close(nil) }),
        ]
        for (name, change) in changes {
            let (doc, editor) = makeEditor(catastrophic)
            let bar = makeBar(editor, pattern: "(a+)+$", replacement: "x")
            bar.timeLimitOverride = 20
            let task = try XCTUnwrap(bar.startReplaceAll(), name)
            let start = Date()
            change(bar)
            await task.value
            XCTAssertLessThan(Date().timeIntervalSince(start), 5, name)
            XCTAssertFalse(bar.isReplacing, name)
            XCTAssertFalse(doc.undoManager.canUndo, name)
            bar.close(nil)
        }
    }

    /// ICU giving up in the middle is not a complete search: nothing is replaced, no count, and the reason is shown.
    func testEngineGivingUpChangesNothing() async throws {
        let pattern = #"x\d|(?:a|b)*c"#
        let text = "x1 x2 x3 " + String(repeating: "ab", count: 3_000_000) + " x4 x5"
        let (doc, editor) = makeEditor(text)
        let bar = makeBar(editor, pattern: pattern, replacement: "y")
        await (try XCTUnwrap(bar.startReplaceAll())).value
        XCTAssertTrue(editor.textView.string == text)
        XCTAssertFalse(doc.undoManager.canUndo)
        XCTAssertEqual(bar.lastMessage, L("Выражение слишком сложное для этого текста. Ничего не заменено.",
                                          "The pattern is too complex for this text. Nothing was replaced."))
        XCTAssertEqual(bar.statusText, L("⚠︎ сложное выражение", "⚠︎ pattern too complex"))

        let wc = makeWindow(state(pattern, text, replacement: "y"))
        await evaluate(wc)
        guard case .tooComplex = wc.evaluation else { return XCTFail("expected .tooComplex") }
        XCTAssertTrue(wc.statusLabel.stringValue.contains(L("слишком сложное", "too complex")))
        XCTAssertEqual(wc.table.numberOfRows, 3)
        XCTAssertEqual(wc.previewView.string, "")
    }

    /// Replace All whose text changes during the background search changes nothing and says why.
    func testReplaceAllAfterEditDuringSearchChangesNothing() async throws {
        let big = String(repeating: "ab ", count: 300_000)
        let (doc, editor) = makeEditor(big)
        let bar = makeBar(editor, pattern: "(a)", replacement: "$1$1")
        let task = try XCTUnwrap(bar.startReplaceAll(), "a large replace goes to the background")
        doc.undoManager.beginUndoGrouping()
        editor.textView.insertText("z", replacementRange: NSRange(location: 0, length: 0))
        doc.undoManager.endUndoGrouping()
        await task.value
        XCTAssertTrue(editor.textView.string == "z" + big)
        XCTAssertEqual(bar.lastMessage, L("Текст изменился во время поиска. Ничего не заменено.",
                                          "The text changed during the search. Nothing was replaced."))
    }

    /// Changing any part of the request during a background Replace All leaves the text alone and says why.
    func testReplaceAllAfterRequestChangeChangesNothing() async throws {
        let big = String(repeating: "ab ", count: 300_000)
        let changes: [(String, (FindBar) -> Void)] = [
            ("pattern", { $0.findField.stringValue = "b" }),
            ("replacement", { $0.replaceField.stringValue = "Y" }),
            ("case", { $0.caseBox.performClick(nil) }),
            ("scope", { $0.selectionBox.performClick(nil) }),
            ("cleared", { $0.findField.stringValue = "" }),
        ]
        for (name, change) in changes {
            let (doc, editor) = makeEditor(big)
            let bar = makeBar(editor, pattern: "(a)", replacement: "X")
            editor.textView.setSelectedRange(NSRange(location: 0, length: 30))
            let task = try XCTUnwrap(bar.startReplaceAll(), name)
            change(bar)
            await task.value
            XCTAssertTrue(editor.textView.string == big, name)
            XCTAssertFalse(doc.undoManager.canUndo, name)
            XCTAssertEqual(bar.lastMessage, L("Запрос изменился во время поиска. Ничего не заменено.",
                                              "The search settings changed during the search. Nothing was replaced."), name)
        }
    }

    /// A background jump is dropped if the request changed or the caret was moved meanwhile. The result is applied on
    /// the main actor, so a change made before the first `await` always comes first, however fast the search is.
    func testNavigationAfterRequestOrCaretChangeIsDropped() async throws {
        let text = String(repeating: "ab ", count: 10) + "ab1"
        let start = NSRange(location: 0, length: 0)
        let moved = NSRange(location: 9, length: 0)
        let match = NSRange(location: 30, length: 3)
        let changes: [(String, NSRange, (FindBar, ZTextView) -> Void)] = [
            ("unchanged", match, { _, _ in }),
            ("replacement does not matter", match, { bar, _ in bar.replaceField.stringValue = "Y" }),
            ("cleared", start, { bar, _ in bar.findField.stringValue = "" }),
            ("regex off", start, { bar, _ in bar.regexBox.performClick(nil) }),
            ("caret moved", moved, { _, tv in tv.setSelectedRange(moved) }),
        ]
        for (name, expected, change) in changes {
            let (_, editor) = makeEditor(text)
            let bar = makeBar(editor, pattern: #"\w+\d"#)
            bar.skipsInPlaceSearch = true
            editor.textView.setSelectedRange(start)
            let task = try XCTUnwrap(bar.find(forward: true), name)
            change(bar, editor.textView)
            await task.value
            XCTAssertEqual(editor.textView.selectedRange(), expected, name)
        }
    }

    /// A large Replace All in the background still replaces everything as one undo step.
    func testBackgroundReplaceAllIsOneUndoStep() async throws {
        let big = String(repeating: "ab ", count: 300_000)
        let (doc, editor) = makeEditor(big)
        let bar = makeBar(editor, pattern: "(a)", replacement: "$1$1")
        let task = try XCTUnwrap(bar.startReplaceAll())
        await task.value
        XCTAssertNil(bar.lastMessage)
        XCTAssertTrue(editor.textView.string == String(repeating: "aab ", count: 300_000))
        doc.undoManager.undo()
        XCTAssertTrue(editor.textView.string == big)
    }

    /// The counter of a large text comes from the background, with the index of the selected match.
    func testCountInBackground() {
        let big = String(repeating: "word ", count: 400_000)
        let (_, editor) = makeEditor(big)
        editor.textView.setSelectedRange(NSRange(location: 5, length: 4))
        let bar = makeBar(editor, pattern: "word", regex: false)
        bar.refresh()
        spin(until: 5) { bar.statusText == "2 / 400000" }
        XCTAssertEqual(bar.statusText, "2 / 400000")
    }
}
