import AppKit
import ZNotesCore

/// The state behind «Исправить кодировку текста…»: the text to repair, the chosen pair, the result.
/// Nothing in the document changes until `apply()`.
@MainActor
final class MojibakeSession {
    enum Outcome: Equatable { case applied, stale, notReady }

    static let previewLimit = 50_000

    private struct Piece {
        let range: NSRange
        let text: String
    }

    private weak var document: Document?
    private weak var view: ZTextView?
    private let pieces: [Piece]
    private let revision: UInt64
    private var task: Task<Void, Never>?
    private var generation = 0
    private var repaired: [String] = []

    private(set) var readAs: TextEncoding = .windows1251
    private(set) var actual: TextEncoding = .utf8
    private(set) var suggested: MojibakeRepair.Pair?
    private(set) var isReady = false
    /// The likely pair has been looked for, and the preview is of it (end-to-end tests wait for it).
    private(set) var isSettled = false
    private(set) var preview = ""
    private(set) var unrecoverable = 0
    var onChange: (() -> Void)?

    /// `nil` when there is nothing to repair.
    init?(document: Document, view: ZTextView) {
        let text = view.string as NSString
        var ranges: [NSRange]
        if let block = view.block {
            let editor = BlockEditor(
                text: text, lines: view.lineIndex, columns: Columns(tabWidth: view.options.tabWidth))
            ranges = editor.segments(block).map(\.range)
        } else {
            ranges = MultiCursor.normalize(view.allSelectionRanges)
        }
        ranges.removeAll { $0.length == 0 }
        if ranges.isEmpty, text.length > 0, view.block?.width ?? 0 == 0 {
            ranges = [NSRange(location: 0, length: text.length)]
        }
        guard !ranges.isEmpty else { return nil }
        self.document = document
        self.view = view
        revision = document.revision
        pieces = ranges.map { Piece(range: $0, text: text.substring(with: $0)) }
    }

    /// Finds the likely pair, then repairs. The returned task finishes when the preview is ready.
    @discardableResult
    func begin() -> Task<Void, Never> {
        let sample = pieces.map(\.text).joined(separator: "\n")
        let first = select(readAs: readAs, actual: actual)
        let initial = generation
        return Task { [weak self] in
            defer { self?.isSettled = true }
            let pair = await Task.detached(priority: .userInitiated) { MojibakeRepair.suggest(for: sample) }.value
            guard let self, let pair else { await first.value; return }
            self.suggested = pair
            // The user picked a pair while the suggestion was being computed: keep it.
            guard self.generation == initial else {
                self.onChange?()
                return
            }
            await self.select(readAs: pair.readAs, actual: pair.actual).value
        }
    }

    @discardableResult
    func select(readAs: TextEncoding, actual: TextEncoding) -> Task<Void, Never> {
        self.readAs = readAs
        self.actual = actual
        generation += 1
        let current = generation
        task?.cancel()
        isReady = false
        onChange?()
        let sources = pieces.map(\.text)
        let worker = Task.detached(priority: .userInitiated) {
            try sources.map { try MojibakeRepair.repair($0, readAs: readAs, actual: actual) }
        }
        let task = Task { [weak self] in
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard let self, current == self.generation, case .success(let results) = result else { return }
            self.repaired = results.map(\.text)
            self.unrecoverable = results.reduce(0) { $0 + $1.unrecoverable }
            self.preview = String(self.repaired.joined(separator: "\n").prefix(Self.previewLimit))
            self.isReady = true
            self.onChange?()
        }
        self.task = task
        return task
    }

    func cancel() {
        generation += 1
        task?.cancel()
    }

    /// Replaces only the repaired ranges, as one undoable change.
    func apply() -> Outcome {
        guard isReady, let document, let view else { return .notReady }
        // Not `contentVersion`: unfinished input (a dead key, an input method) changes the text without it.
        guard document.revision == revision else { return .stale }
        var edits = [TextEdit]()
        var selection = [NSRange]()
        var shift = 0
        for (piece, text) in zip(pieces, repaired) {
            edits.append(TextEdit(piece.range, text))
            selection.append(NSRange(location: piece.range.location + shift, length: text.utf16.count))
            shift += text.utf16.count - piece.range.length
        }
        view.setBlock(nil)
        view.apply(edits, selection: selection, actionName: L("Исправить кодировку", "Fix Encoding"))
        return .applied
    }
}

/// The sheet: two encoding pop-ups, a preview of the result, the number of lost characters.
@MainActor
final class MojibakePanel: NSObject {
    /// One sheet per window; a panel is retained while its sheet is open.
    private static var open: [ObjectIdentifier: MojibakePanel] = [:]

    private let session: MojibakeSession
    private let sheet: NSWindow
    private weak var parent: NSWindow?
    private let readPopup = NSPopUpButton()
    private let actualPopup = NSPopUpButton()
    private let hint = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let previewView = NSTextView()
    private let applyButton = NSButton()

    static func present(_ session: MojibakeSession, in window: NSWindow) {
        let key = ObjectIdentifier(window)
        guard open[key] == nil else { return }
        let panel = MojibakePanel(session: session, parent: window)
        open[key] = panel
        window.beginSheet(panel.sheet)
        session.begin()
    }

    private init(session: MojibakeSession, parent: NSWindow) {
        self.session = session
        self.parent = parent
        sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 420), styleMask: [.titled], backing: .buffered,
            defer: true)
        sheet.isReleasedWhenClosed = false
        super.init()
        build()
        session.onChange = { [weak self] in self?.refresh() }
    }

    private func build() {
        sheet.title = L("Исправить кодировку текста", "Fix Text Encoding")
        for popup in [readPopup, actualPopup] {
            for encoding in TextEncoding.allCases { popup.addItem(withTitle: encoding.displayName) }
            popup.target = self
            popup.action = #selector(choiceChanged)
        }
        readPopup.selectItem(at: TextEncoding.allCases.firstIndex(of: session.readAs) ?? 0)
        actualPopup.selectItem(at: TextEncoding.allCases.firstIndex(of: session.actual) ?? 0)
        let form = NSGridView(views: [
            [NSTextField(labelWithString: L("Прочитан как", "Was read as")), readPopup],
            [NSTextField(labelWithString: L("На самом деле", "Really is")), actualPopup],
        ])
        form.columnSpacing = 8
        form.rowSpacing = 6
        hint.textColor = .secondaryLabelColor
        previewView.isEditable = false
        previewView.isRichText = false
        previewView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        previewView.isVerticallyResizable = true
        previewView.autoresizingMask = [.width]
        previewView.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView()
        scroll.documentView = previewView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        status.lineBreakMode = .byWordWrapping
        status.maximumNumberOfLines = 2
        applyButton.title = L("Применить", "Apply")
        applyButton.bezelStyle = .rounded
        applyButton.keyEquivalent = "\r"
        applyButton.target = self
        applyButton.action = #selector(applyTapped)
        let cancel = NSButton(title: L("Отмена", "Cancel"), target: self, action: #selector(cancelTapped))
        cancel.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [cancel, applyButton])
        buttons.spacing = 8
        let stack = NSStackView(views: [form, hint, scroll, status, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        scroll.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 16).isActive = true
        scroll.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -16).isActive = true
        buttons.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -16).isActive = true
        sheet.contentView = stack
        refresh()
    }

    private func refresh() {
        let all = TextEncoding.allCases
        if let index = all.firstIndex(of: session.readAs) { readPopup.selectItem(at: index) }
        if let index = all.firstIndex(of: session.actual) { actualPopup.selectItem(at: index) }
        if let pair = session.suggested {
            hint.stringValue = L(
                "Предложено: прочитан как \(pair.readAs.displayName), на самом деле \(pair.actual.displayName).",
                "Suggested: read as \(pair.readAs.displayName), really \(pair.actual.displayName).")
        } else {
            hint.stringValue = ""
        }
        applyButton.isEnabled = session.isReady
        if session.isReady {
            previewView.string = session.preview
            status.stringValue = session.unrecoverable == 0
                ? L("Все символы восстановлены.", "All characters restored.")
                : L(
                    "Невосстановимых символов: \(session.unrecoverable). Они заменены на «\u{FFFD}».",
                    "Unrecoverable characters: \(session.unrecoverable). They become “\u{FFFD}”.")
        } else {
            status.stringValue = L("Подсчёт…", "Working…")
        }
    }

    @objc private func choiceChanged() {
        let all = TextEncoding.allCases
        guard all.indices.contains(readPopup.indexOfSelectedItem), all.indices.contains(actualPopup.indexOfSelectedItem)
        else { return }
        session.select(readAs: all[readPopup.indexOfSelectedItem], actual: all[actualPopup.indexOfSelectedItem])
    }

    @objc private func applyTapped() {
        switch session.apply() {
        case .applied: close()
        case .stale:
            status.stringValue = L("Текст изменился. Результат не применён.", "Text changed. Result discarded.")
            applyButton.isEnabled = false
        case .notReady: break
        }
    }

    @objc private func cancelTapped() { close() }

    private func close() {
        session.cancel()
        session.onChange = nil
        sheet.orderOut(nil)
        guard let parent else { return }
        parent.endSheet(sheet)
        Self.open[ObjectIdentifier(parent)] = nil
    }
}

extension UnencodableCharacter {
    /// «Символа «и» (U+0438) нет в Windows-1252: строка 1, столбец 6.»
    func message(for encoding: TextEncoding) -> String {
        let code = String(format: "U+%04X", scalar.value)
        if scalar.properties.generalCategory == .control || scalar.properties.isWhitespace {
            return L(
                "Символа \(code) нет в \(encoding.displayName): строка \(line), столбец \(column).",
                "\(code) is not in \(encoding.displayName): line \(line), column \(column).")
        }
        return L(
            "Символа «\(scalar)» (\(code)) нет в \(encoding.displayName): строка \(line), столбец \(column).",
            "“\(scalar)” (\(code)) is not in \(encoding.displayName): line \(line), column \(column).")
    }
}
