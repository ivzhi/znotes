import AppKit
import ZNotesCore

/// The list of words and snippets under the caret. One for the application: only the editor with the focus has it.
///
/// The words are collected once for a word being typed, and further typing only narrows them. The focus stays in the
/// text: the editor gives its keys to `handle(_:in:)` first.
@MainActor
final class CompletionController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = CompletionController()
    /// The list opens by itself after so many characters of a word.
    static let typedToOpen = 2

    /// The words for one word being typed; it is at `start`.
    private struct Session {
        weak var view: ZTextView?
        var start: Int
        var collector: WordCollector
        /// What was typed when the candidates were collected.
        var prefix: String
        var candidates: [WordCollector.Candidate]
        /// Those of the language, where code may go.
        var snippets: [Snippet]
        /// The caret this is about; anywhere else it is over.
        var caret: Int
        /// Opened with the key: stays with one character, too.
        var requested: Bool
        /// Closed with Esc: does not open by itself for this word.
        var dismissed = false
    }

    private var session: Session?
    /// A row of the list: a word, or a snippet by its abbreviation.
    private struct Entry {
        var word: String
        var snippet: Snippet?
    }

    private var entries: [Entry] = []
    /// The words shown; empty while the list is closed.
    var items: [String] { entries.map(\.word) }
    /// Which of them are snippets.
    var snippetRows: IndexSet { IndexSet(entries.indices.filter { entries[$0].snippet != nil }) }
    private(set) var selected = 0
    /// ↑ or ↓ was pressed in the list as it is now.
    private var arrowed = false
    private var panel: CompletionPanel?
    private var observers: [NSObjectProtocol] = []

    func isOpen(for view: ZTextView) -> Bool { !entries.isEmpty && session?.view === view }

    // MARK: What happens to the text

    /// A character of a word was typed.
    func typed(in view: ZTextView) {
        guard let caret = caret(of: view), let prefix = collector(of: view).prefix(in: view.text, caret: caret) else { return close() }
        if keepDismissed(view: view, prefix: prefix) { return }
        if var current = session, continues(current, view: view, prefix: prefix) {
            current.caret = caret
            session = current
            if !current.requested, !mayOpenByItself(in: view, prefix: prefix) { return hide() }
            return show(current, typed: view.text.substring(with: prefix))
        }
        close()
        guard view.options.autoComplete, mayOpenByItself(in: view, prefix: prefix) else { return }
        open(in: view, prefix: prefix, collector: collector(of: view), requested: false)
    }

    /// Something was deleted: an open list follows, a closed one stays closed.
    func deleted(in view: ZTextView) {
        if let caret = caret(of: view), let prefix = collector(of: view).prefix(in: view.text, caret: caret),
           keepDismissed(view: view, prefix: prefix) { return }
        guard isOpen(for: view), var current = session, let caret = caret(of: view),
              let prefix = current.collector.prefix(in: view.text, caret: caret), prefix.location == current.start,
              prefix.length >= (current.requested ? 1 : Self.typedToOpen) else { return close() }
        let typed = view.text.substring(with: prefix)
        if typed.lowercased().hasPrefix(current.prefix.lowercased()) {
            current.caret = caret
            session = current
            show(current, typed: typed)
        } else {
            // Shorter than what the words were collected for.
            open(in: view, prefix: prefix, collector: current.collector, requested: current.requested)
        }
    }

    /// The word closed with Esc stays without the list while any of it is left, whatever is typed or deleted.
    private func keepDismissed(view: ZTextView, prefix: NSRange) -> Bool {
        guard let current = session, current.dismissed, current.view === view, current.start == prefix.location,
              prefix.length > 0 else { return false }
        session?.caret = NSMaxRange(prefix)
        return true
    }

    /// The key of the command: also where the list does not open by itself.
    func request(in view: ZTextView) {
        guard view.isEditable, !view.hasMarkedText(), let caret = caret(of: view), let prefix = collector(of: view).prefix(in: view.text, caret: caret) else { return NSSound.beep() }
        open(in: view, prefix: prefix, collector: collector(of: view), requested: true)
        if entries.isEmpty { NSSound.beep() }
    }

    /// The caret or the selection is somewhere else than the list is about.
    func selectionChanged(in view: ZTextView) {
        guard let current = session, current.view === view, caret(of: view) != current.caret else { return }
        close()
    }

    // MARK: Keys

    /// The one entry for the keys of an open list. False when the list is closed or the key is not its own.
    func handle(_ selector: Selector, in view: ZTextView) -> Bool {
        guard isOpen(for: view), let current = session, !view.hasMarkedText() else { return false }
        // A list nobody sees takes no keys.
        guard caret(of: view) == current.caret, isOnScreen(current, in: view) else {
            close()
            return false
        }
        // ⇧Enter and ⇧Tab come as the same or other commands and are for the text.
        let shifted = view.keyModifiers().contains(.shift)
        switch selector {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            let step = selector == #selector(NSResponder.moveUp(_:)) ? entries.count - 1 : 1
            arrowed = true
            select((selected + step) % entries.count)
        // Enter after an abbreviation typed in full is for the text, the snippet is for Tab.
        case #selector(NSResponder.insertNewline(_:)) where !shifted && !arrowed && selected == 0 && isAbbreviationTyped(current, in: view):
            close()
            return false
        case #selector(NSResponder.insertNewline(_:)) where !shifted, #selector(NSResponder.insertTab(_:)) where !shifted:
            accept()
        case #selector(NSResponder.cancelOperation(_:)):
            session?.dismissed = true
            hide()
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertBacktab(_:)),
             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            close()
            return false
        default: return false
        }
        return true
    }

    /// Puts the selected word or snippet in place of what is typed, as one step of Undo.
    func accept() {
        guard let current = session, let view = current.view, entries.indices.contains(selected),
              caret(of: view) == current.caret, current.start <= current.caret else { return close() }
        let word = entries[selected].word
        let range = NSRange(location: current.start, length: current.caret - current.start)
        let snippet = entries[selected].snippet
        close()
        if let snippet {
            return SnippetSession.insert(snippet, replacing: range, typed: view.text.substring(with: range), in: view)
        }
        view.apply([TextEdit(range, word)],
                   selection: [NSRange(location: range.location + (word as NSString).length, length: 0)],
                   actionName: L("Дополнение", "Completion", context: "undo"))
    }

    func close() {
        session = nil
        hide()
    }

    func close(for view: ZTextView) {
        if session?.view === view { close() }
    }

    // MARK: Rules

    private func caret(of view: ZTextView) -> Int? {
        let selection = view.selectedRange()
        return selection.length == 0 && !view.hasMultiSelection ? selection.location : nil
    }

    private func collector(of view: ZTextView) -> WordCollector { WordCollector(language: view.options.language) }

    private func continues(_ current: Session, view: ZTextView, prefix: NSRange) -> Bool {
        current.view === view && current.start == prefix.location && current.collector.language?.id == view.options.language?.id
            && view.text.substring(with: prefix).lowercased().hasPrefix(current.prefix.lowercased())
    }

    /// Not in plain text, a short or a very long line, a number, a string, a comment or the middle of a word.
    private func mayOpenByItself(in view: ZTextView, prefix: NSRange) -> Bool {
        guard view.options.autoComplete, let language = view.options.language, prefix.length >= Self.typedToOpen else { return false }
        let text = view.text, caret = NSMaxRange(prefix)
        let first = text.character(at: prefix.location)
        if first >= 0x30 && first <= 0x39 { return false }
        if caret < text.length, WordCollector(language: language).isWordCharacter(text.character(at: caret)) { return false }
        let line = view.lineIndex.contentRange(ofLine: view.lineIndex.line(at: caret))
        if line.length > SyntaxHighlighter.longestLine { return false }
        // Knows the strings and comments, also when the colors are off.
        guard let highlighter = (view.delegate as? EditorController)?.scanner else { return false }
        let tokens = highlighter.tokens(in: text, range: NSRange(location: caret - 1, length: 1))
        return !tokens.contains { $0.kind == .string || $0.kind == .comment || $0.kind == .number }
    }

    private func open(in view: ZTextView, prefix: NSRange, collector: WordCollector, requested: Bool) {
        let typed = view.text.substring(with: prefix)
        let new = Session(view: view, start: prefix.location, collector: collector, prefix: typed,
                          candidates: collector.candidates(in: view.text, prefix: prefix),
                          snippets: snippets(in: view, prefix: prefix, collector: collector), caret: NSMaxRange(prefix),
                          requested: requested)
        session = new
        show(new, typed: typed)
    }

    /// The snippets the word at `prefix` may turn into: not in a string or a comment, not after a dot, not in the middle
    /// of a word; in HTML only between tags. A cell of a table is one line: only those of one line go there.
    private func snippets(in view: ZTextView, prefix: NSRange, collector: WordCollector) -> [Snippet] {
        guard let language = view.options.language else { return [] }
        let all = Snippet.all(for: language.id)
        let text = view.text, start = prefix.location, caret = NSMaxRange(prefix)
        guard !all.isEmpty, let scanner = (view.delegate as? EditorController)?.scanner,
              start == 0 || text.character(at: start - 1) != 0x2E,
              caret == text.length || !collector.isWordCharacter(text.character(at: caret)) else { return [] }
        if caret > 0, scanner.tokens(in: text, range: NSRange(location: caret - 1, length: 1))
            .contains(where: { $0.kind == .string || $0.kind == .comment }) { return [] }
        if language.id == "html", !HTMLTags.isMarkup(in: text, at: start, scanner: scanner) { return [] }
        return view.isInTableCell ? all.filter { !$0.body.contains("\n") } : all
    }

    // MARK: The panel

    /// The snippet typed in full comes first, the rest after the words.
    private func show(_ current: Session, typed: String) {
        let words = current.collector.matches(current.candidates, typed: typed)
        let key = key(for: typed, in: current)
        let snippets = current.snippets.filter { $0.trigger.hasPrefix(key) }
        func entry(_ s: Snippet) -> Entry { Entry(word: s.trigger, snippet: s) }
        let found = snippets.filter { $0.trigger == key }.map(entry) + words.map { Entry(word: $0) }
            + snippets.filter { $0.trigger != key }.map(entry)
        guard !found.isEmpty, let view = current.view else { return hide() }
        entries = found
        selected = 0
        arrowed = false
        let panel = self.panel ?? makePanel()
        panel.table.reloadData()
        select(0)
        // Typing shows the caret a moment later; the list needs it now.
        if !isOnScreen(current, in: view) { view.scrollRangeToVisible(NSRange(location: current.caret, length: 0)) }
        observe(view)
        place(panel, in: view)
    }

    /// The word under the caret is the whole abbreviation of the first row.
    private func isAbbreviationTyped(_ current: Session, in view: ZTextView) -> Bool {
        guard let trigger = entries.first?.snippet?.trigger else { return false }
        let typed = view.text.substring(with: NSRange(location: current.start, length: current.caret - current.start))
        return trigger == key(for: typed, in: current)
    }

    /// What the abbreviations are compared with.
    private func key(for typed: String, in current: Session) -> String {
        current.collector.language?.ignoresCase == true ? typed.lowercased() : typed
    }

    private func isOnScreen(_ current: Session, in view: ZTextView) -> Bool {
        guard let word = view.caretRect(at: current.start) else { return false }
        return view.visibleRect.intersects(word.insetBy(dx: -1, dy: 0))
    }

    /// Takes the panel away; the words stay for the word being typed.
    private func hide() {
        entries = []
        selected = 0
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let panel else { return }
        // The table must forget the rows together with the words.
        panel.table.reloadData()
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func makePanel() -> CompletionPanel {
        let new = CompletionPanel()
        new.table.dataSource = self
        new.table.delegate = self
        new.table.target = self
        new.table.action = #selector(clicked(_:))
        panel = new
        return new
    }

    /// Under the word, or above it when there is no room below. A word that has left the screen ends the list.
    private func place(_ panel: CompletionPanel, in view: ZTextView) {
        guard let current = session else { return }
        guard isOnScreen(current, in: view) else { return close() }
        guard let window = view.window, window.isVisible, let caret = view.caretRect(at: current.start) else {
            panel.parent?.removeChildWindow(panel)
            return panel.orderOut(nil)
        }
        let font = view.font ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
        panel.font = font
        let widest = entries.prefix(200).reduce(CGFloat(0)) { max($0, title(of: $1, font: font).size().width) }
        let size = NSSize(width: min(420, max(160, ceil(widest) + 32)),
                          height: CGFloat(min(entries.count, 10)) * panel.rowHeight + 8)
        let anchor = window.convertToScreen(view.convert(caret, to: nil))
        let screen = window.screen?.visibleFrame ?? anchor.insetBy(dx: -1000, dy: -1000)
        var origin = NSPoint(x: anchor.minX - 10, y: anchor.minY - size.height - 2)
        if origin.y < screen.minY { origin.y = anchor.maxY + 2 }
        origin.x = max(screen.minX, min(origin.x, screen.maxX - size.width))
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
    }

    /// The list goes with the text when it scrolls and goes away with the focus of the window.
    private func observe(_ view: ZTextView) {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        if let clip = view.enclosingScrollView?.contentView {
            observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let panel = self.panel, let view = self.session?.view else { return }
                    self.place(panel, in: view)
                }
            })
        }
        if let window = view.window {
            observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            })
        }
    }

    private func select(_ row: Int) {
        selected = row
        panel?.table.selectRowIndexes([row], byExtendingSelection: false)
        panel?.table.scrollRowToVisible(row)
    }

    @objc private func clicked(_ sender: NSTableView) { click(row: sender.clickedRow) }

    /// A click on a row of the list; -1 is the empty part of it.
    func click(row: Int) {
        guard entries.indices.contains(row) else { return }
        select(row)
        accept()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("word")
        // The table may still ask about the rows of a list that is gone.
        guard entries.indices.contains(row) else { return nil }
        let field = tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? {
            let new = NSTextField(labelWithString: "")
            new.identifier = id
            new.lineBreakMode = .byTruncatingTail
            return new
        }()
        field.attributedStringValue = title(of: entries[row], font: panel?.font ?? .monospacedSystemFont(ofSize: 13, weight: .regular))
        return field
    }

    /// The word, and for a snippet the mark that tells it from a word (FR-43).
    private func title(of entry: Entry, font: NSFont) -> NSAttributedString {
        let cut = NSMutableParagraphStyle()
        cut.lineBreakMode = .byTruncatingTail
        let title = NSMutableAttributedString(string: entry.word, attributes:
            [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: cut])
        if entry.snippet != nil {
            title.append(NSAttributedString(string: "  " + L("заготовка", "snippet"), attributes:
                [.font: NSFont.systemFont(ofSize: max(9, font.pointSize - 2)), .foregroundColor: NSColor.secondaryLabelColor,
                 .paragraphStyle: cut]))
        }
        return title
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { CompletionRow() }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if let row = panel?.table.selectedRow, entries.indices.contains(row) { selected = row }
    }
}

/// The chosen row is as clear as in a list with the focus, which this one never has.
private final class CompletionRow: NSTableRowView {
    override var isEmphasized: Bool {
        get { true }
        set {}
    }
}

/// A list that never takes the focus from the text.
private final class CompletionPanel: NSPanel {
    let table = NSTableView()
    var font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) {
        didSet { table.rowHeight = ceil(font.ascender - font.descender + font.leading) + 4 }
    }
    var rowHeight: CGFloat { table.rowHeight + table.intercellSpacing.height }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        hidesOnDeactivate = true
        level = .popUpMenu
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("word"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsEmptySelection = false
        table.refusesFirstResponder = true
        table.setAccessibilityLabel(L("Варианты дополнения", "Completions"))

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let background = NSVisualEffectView()
        background.material = .menu
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 6
        background.layer?.masksToBounds = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -4),
            scroll.topAnchor.constraint(equalTo: background.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -4),
        ])
        contentView = background
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
