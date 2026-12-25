import AppKit
import ZNotesCore

/// Where and why a text is not JSON, in the words of the interface.
struct JSONProblem: Equatable {
    /// UTF-16 offset in the document.
    let offset: Int
    /// 1-based, the column in UTF-16 units, as in the status bar.
    let line: Int
    let column: Int
    let kind: JSONError.Kind

    init(_ error: JSONError, from start: Int, in lines: LineIndex) {
        offset = start + error.offset
        let row = lines.line(at: offset)
        line = row + 1
        column = offset - lines.start(ofLine: row) + 1
        kind = error.kind
    }

    var message: String {
        kind == .empty
            ? L("Документ пуст", "The document is empty")
            : L("JSON: стр \(line), кол \(column) — \(kind.reason)", "JSON: Ln \(line), Col \(column): \(kind.reason)")
    }
}

extension JSONError.Kind {
    var reason: String {
        switch self {
        case .empty: return L("Документ пуст", "The document is empty")
        case .unexpectedEnd: return L("неожиданный конец текста", "unexpected end of text")
        case .expectedValue: return L("здесь нужно значение", "a value is expected")
        case .expectedKey: return L("ключ должен быть строкой в двойных кавычках", "a key must be a string in double quotes")
        case .expectedColon: return L("после ключа нужно двоеточие", "a colon is expected after the key")
        case .expectedCommaOrBracket: return L("нужна запятая или ]", "a comma or ] is expected")
        case .expectedCommaOrBrace: return L("нужна запятая или }", "a comma or } is expected")
        case .trailingComma: return L("лишняя запятая", "trailing comma")
        case .trailingContent: return L("лишний текст после значения", "extra text after the value")
        case .comment: return L("в JSON нет комментариев", "comments are not allowed in JSON")
        case .singleQuote: return L("нужны двойные кавычки", "double quotes are required")
        case .unterminatedString: return L("строка не закрыта", "the string is not closed")
        case .invalidEscape: return L("неверная escape-последовательность", "invalid escape sequence")
        case .controlCharacter: return L("управляющий символ внутри строки", "control character in a string")
        case .invalidNumber: return L("неверная запись числа", "invalid number")
        case .resultTooLarge: return L("результат слишком большой", "the result is too large")
        }
    }
}

/// The check of one tab while its text is typed: a tab with the language JSON is checked in the background after a pause,
/// the first error is underlined and told in the status bar.
@MainActor
final class JSONDiagnostics {
    static let pause = Duration.milliseconds(400)

    private unowned let editor: EditorController
    private(set) var error: JSONProblem?
    private var active = false
    private var pending: Task<Void, Never>?

    init(editor: EditorController) { self.editor = editor }

    deinit { pending?.cancel() }

    /// The language of the tab or the settings may have changed.
    func configure() {
        let document = editor.document
        // `.jsonc` is not JSON (it has comments), unless the user says it is.
        let wanted = editor.settings.validateJSON && document.language?.id == "json"
            && (document.languageOverride != nil || document.fileURL?.pathExtension.lowercased() != "jsonc")
        guard wanted != active else { return }
        active = wanted
        textChanged()
    }

    /// What was found is about another text now: it goes, and the check starts again after a pause.
    func textChanged() {
        pending?.cancel()
        pending = nil
        show(nil)
        guard active else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.pause)
            guard !Task.isCancelled else { return }
            await self?.check()
        }
    }

    /// Waits for the check that is on its way, if any.
    func finish() async { await pending?.value }

    private func check() async {
        let version = editor.document.contentVersion
        let text = editor.textView.string
        let worker = Task.detached(priority: .utility) { () -> JSONError? in
            do { try JSONScanner.check(text) } catch { return error as? JSONError }
            return nil
        }
        let found = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, editor.document.contentVersion == version else { return }
        // An empty document is not a mistake while it is typed.
        show(found.flatMap { $0.kind == .empty ? nil : JSONProblem($0, from: 0, in: editor.lineIndex) })
    }

    private func show(_ problem: JSONProblem?) {
        guard problem != error else { return }
        error = problem
        editor.textView.errorMark = problem?.offset
        editor.onSelectionChange?() // the status bar
    }
}
