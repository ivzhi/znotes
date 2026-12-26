import AppKit
import XCTest
import ZNotesCore

@testable import ZNotesApp

/// «Исправить кодировку текста…»: the session behind the sheet (FR-39…41, AC-24, AC-26).
final class EncodingFixTests: XCTestCase {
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

    // AC-24: preview first, only the selection changes, one ⌘Z.
    @MainActor
    func testSelectionIsRepairedAfterPreviewAndUndoneInOneStep() async throws {
        let original = "РџСЂРёРІРµС‚ и ещё"
        await withEditor(original) { document, view in
            view.setSelectedRange(NSRange(location: 0, length: 12))
            let session = try! XCTUnwrap(MojibakeSession(document: document, view: view))
            await session.select(readAs: .windows1251, actual: .utf8).value
            XCTAssertTrue(session.isReady)
            XCTAssertEqual(session.preview, "Привет")
            XCTAssertEqual(view.string, original, "nothing changes before «Применить»")
            XCTAssertFalse(document.isDirty)
            XCTAssertEqual(session.apply(), .applied)
            XCTAssertEqual(view.string, "Привет и ещё")
            XCTAssertTrue(document.isDirty)
            document.undoManager.undo()
            XCTAssertEqual(view.string, original)
        }
    }

    // FR-41
    @MainActor
    func testPairIsSuggested() async {
        await withEditor("РџСЂРёРІРµС‚, РјРёСЂ! Р­С‚Рѕ С‚РµРєСЃС‚.") { document, view in
            let session = try! XCTUnwrap(MojibakeSession(document: document, view: view))
            await session.begin().value
            XCTAssertEqual(session.suggested, MojibakeRepair.Pair(readAs: .windows1251, actual: .utf8))
            XCTAssertEqual(session.preview, "Привет, мир! Это текст.")
        }
    }

    // AC-26, FR-40: the number is known before anything is applied.
    @MainActor
    func testUnrecoverableCountIsShownBeforeApplying() async {
        let text = "РџСЂР?РІРµС‚"
        await withEditor(text) { document, view in
            let session = try! XCTUnwrap(MojibakeSession(document: document, view: view))
            await session.select(readAs: .windows1251, actual: .utf8).value
            XCTAssertEqual(session.unrecoverable, 1)
            XCTAssertEqual(view.string, text)
        }
    }

    // FR-39: no selection → whole text, in an unsaved tab; the file encoding stays; cancel changes nothing.
    @MainActor
    func testWholeUnsavedTabAndCancel() async {
        await withEditor("РџСЂРёРІРµС‚\nРјРёСЂ") { document, view in
            XCTAssertNil(document.fileURL)
            let session = try! XCTUnwrap(MojibakeSession(document: document, view: view))
            await session.select(readAs: .windows1251, actual: .utf8).value
            XCTAssertEqual(session.preview, "Привет\nмир")
            session.cancel()
            XCTAssertEqual(view.string, "РџСЂРёРІРµС‚\nРјРёСЂ")
            XCTAssertFalse(document.isDirty)
            XCTAssertEqual(session.apply(), .applied, "an applied session leaves the file encoding alone")
            XCTAssertEqual(document.encoding, .utf8)
            XCTAssertEqual(view.string, "Привет\nмир")
        }
    }

    @MainActor
    func testResultIsDiscardedWhenTextChangedMeanwhile() async {
        await withEditor("РџСЂРёРІРµС‚") { document, view in
            let session = try! XCTUnwrap(MojibakeSession(document: document, view: view))
            await session.select(readAs: .windows1251, actual: .utf8).value
            view.apply([TextEdit(NSRange(location: 0, length: 0), "x")])
            XCTAssertEqual(session.apply(), .stale)
            XCTAssertEqual(view.string, "xРџСЂРёРІРµС‚")
        }
    }

    /// Unfinished input (⌥E, an input method) that starts or ends while the sheet is open moves the text to repair.
    @MainActor
    func testResultIsDiscardedAfterUnfinishedInput() async {
        let text = "РџСЂРёРІРµС‚", none = NSRange(location: NSNotFound, length: 0)
        func compose(_ string: String, _ view: ZTextView) {
            view.setMarkedText(string, selectedRange: NSRange(location: string.utf16.count, length: 0), replacementRange: none)
        }
        let cases: [(name: String, before: String?, input: (ZTextView) -> Void, expected: String, outcome: MojibakeSession.Outcome)] = [
            ("started", nil, { compose("´", $0) }, "´" + text, .stale),
            ("started and cancelled", nil, { compose("´", $0); compose("", $0) }, text, .stale),
            ("cancelled", "´", { compose("", $0) }, text, .stale),
            ("committed", "´", { $0.insertText("é", replacementRange: none) }, "é" + text, .stale),
            ("accepted as it is", "?", { $0.unmarkText() }, "?" + text, .stale),
            ("still going on", "?", { _ in }, "?Привет", .applied),
        ]
        for c in cases {
            await withEditor(text) { document, view in
                document.undoManager.beginUndoGrouping()
                defer { document.undoManager.endUndoGrouping() }
                view.setSelectedRange(NSRange(location: 0, length: 0))
                if let before = c.before { compose(before, view) }
                let session = try! XCTUnwrap(MojibakeSession(document: document, view: view), c.name)
                await session.select(readAs: .windows1251, actual: .utf8).value
                c.input(view)
                XCTAssertEqual(session.apply(), c.outcome, c.name)
                XCTAssertEqual(view.string, c.expected, c.name)
            }
        }
    }

    @MainActor
    func testSuggestionDoesNotOverrideTheUsersChoice() async {
        await withEditor("РџСЂРёРІРµС‚, РјРёСЂ!") { document, view in
            let session = try! XCTUnwrap(MojibakeSession(document: document, view: view))
            let suggestion = session.begin()
            let choice = session.select(readAs: .koi8r, actual: .cp866)
            await suggestion.value
            await choice.value
            XCTAssertEqual(session.readAs, .koi8r)
            XCTAssertEqual(session.actual, .cp866)
            XCTAssertTrue(session.isReady)
        }
    }

    @MainActor
    func testEveryWindowKeepsItsOwnSheet() async {
        await withEditor("abc") { first, firstView in
            await withEditor("def") { second, secondView in
                let windows = [firstView.window!, secondView.window!]
                windows.forEach { $0.orderFront(nil) }
                MojibakePanel.present(try! XCTUnwrap(MojibakeSession(document: first, view: firstView)), in: windows[0])
                MojibakePanel.present(try! XCTUnwrap(MojibakeSession(document: second, view: secondView)), in: windows[1])
                for window in windows {
                    let sheet = try! XCTUnwrap(window.attachedSheet)
                    let cancel = try! XCTUnwrap(button(L("Отмена", "Cancel"), in: sheet.contentView!))
                    XCTAssertNotNil(cancel.target)
                    cancel.performClick(nil)
                    XCTAssertNil(window.attachedSheet)
                }
            }
        }
    }

    @MainActor
    private func button(_ title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        return view.subviews.lazy.compactMap { self.button(title, in: $0) }.first
    }

    @MainActor
    func testEmptyTextHasNothingToRepair() async {
        await withEditor("") { document, view in
            XCTAssertNil(MojibakeSession(document: document, view: view))
        }
    }

    // FR-36: the new encodings are in the status bar menu and the main menu, both for reading and saving.
    @MainActor
    func testNewEncodingsAreInTheMenus() {
        let names = ["CP866", "Mac Cyrillic", "ISO-8859-5", "Windows-1252", "ISO-8859-1"]
        let fileMenu = MenuBuilder.fileMenu(nil)
        for title in [L("Перечитать в кодировке", "Reopen with Encoding"), L("Сохранять в кодировке", "Save with Encoding")] {
            let submenu = fileMenu.items.first { $0.title == title }?.submenu
            XCTAssertEqual(submenu?.items.map(\.title).filter(names.contains), names, title)
        }
        XCTAssertEqual(TextEncoding.allCases.map(\.displayName).filter(names.contains), names)
        XCTAssertTrue(MenuBuilder.editMenu().items.contains { $0.title == L("Исправить кодировку текста…", "Fix Text Encoding…") })
    }

    // FR-42
    func testMessageNamesCharacterAndPlace() {
        let bad = TextCodec.firstUnencodable(in: "ab\nc😀", as: .windows1252)
        XCTAssertEqual(bad?.line, 2)
        let message = bad?.message(for: .windows1252) ?? ""
        XCTAssertTrue(message.contains("U+1F600"), message)
        XCTAssertTrue(message.contains("Windows-1252"), message)
        XCTAssertTrue(message.contains("2"), message)
    }
}
