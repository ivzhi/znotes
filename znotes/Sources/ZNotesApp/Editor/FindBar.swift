import AppKit
import ZNotesCore

/// Find / replace bar above the editor: case, whole word, regex (with groups in the replacement), `\n \r \t`, search in
/// selection, match counter and highlighting of every visible match.
final class FindBar: NSView, NSTextFieldDelegate {
    static let rowHeight: CGFloat = 30

    let findField = BreakField()
    let replaceField = BreakField()
    private let countLabel = NSTextField(labelWithString: "")
    let caseBox = NSButton(checkboxWithTitle: "Aa", target: nil, action: nil)
    let wordBox = NSButton(checkboxWithTitle: L("Слово", "Word", note: "checkbox of the search bar: whole words only"), target: nil, action: nil)
    let regexBox = NSButton(checkboxWithTitle: L("Регулярные", "Regex"), target: nil, action: nil)
    let specialsBox = NSButton(checkboxWithTitle: L("Спецсимволы", "Escapes", note: "checkbox of the search bar: read \\n, \\r, \\t as characters"),
                               target: nil, action: nil)
    let selectionBox = NSButton(checkboxWithTitle: L("В выделении", "In Selection"), target: nil, action: nil)
    private var prevButton: NSButton!
    private var nextButton: NSButton!
    private var replaceButton: NSButton!
    private var replaceAllButton: NSButton!
    private var closeButton: NSButton!

    private(set) var replaceMode = false
    /// "In selection" scope captured when the option was turned on.
    private(set) var scope: NSRange?
    var onLayoutChange: (() -> Void)?
    /// A search or a replacement is about to show its place in the text.
    var onNeedsText: (() -> Void)?
    /// The bar closed: the focus goes back.
    var onLeave: (() -> Void)?
    /// The state of `specialsBox` is remembered between launches: called when it changes.
    var onSpecialsChange: ((Bool) -> Void)?
    weak var editor: EditorController? {
        didSet {
            if oldValue !== editor {
                oldValue?.searchHighlight = nil
                scope = nil
                selectionBox.state = .off
                slowExpression = nil
                cancelAll()
                let center = NotificationCenter.default, edited = NSTextStorage.didProcessEditingNotification
                center.removeObserver(self, name: edited, object: nil)
                if let storage = editor?.textView.textStorage {
                    center.addObserver(self, selector: #selector(textEdited(_:)), name: edited, object: storage)
                }
            }
            refresh()
        }
    }
    private var refreshScheduled = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        findField.placeholderString = L("Найти", "Find")
        updateReplaceHint()
        for f in [findField, replaceField] {
            f.documentState = { [weak self] in
                self?.editor.map { [AnyHashable(ObjectIdentifier($0.document)), AnyHashable($0.document.contentVersion)] }
            }
            f.delegate = self
            f.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            f.usesSingleLineMode = true
            f.cell?.isScrollable = true
            f.lineBreakMode = .byClipping
            addSubview(f)
        }
        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countLabel.textColor = .secondaryLabelColor
        countLabel.alignment = .right
        addSubview(countLabel)
        caseBox.toolTip = L("Учитывать регистр", "Match case")
        wordBox.toolTip = L("Целое слово", "Whole word")
        regexBox.toolTip = L("Искать по регулярному выражению. Пример: \\d+ находит любое число",
                             "Search with a regular expression. Example: \\d+ finds any number")
        specialsBox.toolTip = L("\\n — перевод строки LF, \\r — CR, \\t — табуляция, \\\\ — обратная косая черта",
                                "\\n is a LF line break, \\r is a CR, \\t is a tab, \\\\ is a backslash")
        selectionBox.toolTip = L("Искать только в выделенном фрагменте", "Search only in the selected text")
        for b in optionBoxes {
            b.target = self
            b.action = #selector(optionChanged(_:))
            // As the buttons: at the regular size the Russian options do not fit one row in the narrowest window.
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            addSubview(b)
        }
        func button(_ title: String, _ action: Selector, _ tip: String) -> NSButton {
            let b = NSButton(title: title, target: self, action: action)
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.toolTip = tip
            addSubview(b)
            return b
        }
        prevButton = button("◀︎", #selector(findPrevious(_:)), L("Найти ранее (⌘⇧G, ⇧↩)", "Find previous (⌘⇧G, ⇧↩)"))
        nextButton = button("▶︎", #selector(findNext(_:)), L("Найти далее (⌘G, ↩)", "Find next (⌘G, ↩)"))
        replaceButton = button(L("Заменить", "Replace"), #selector(replaceOne(_:)), L("Заменить и найти далее (↩)", "Replace and find next (↩)"))
        replaceAllButton = button(L("Заменить все", "Replace All"), #selector(replaceAll(_:)), L("Заменить все одним шагом отмены (⌥⌘G)", "Replace all in one undo step (⌥⌘G)"))
        closeButton = button("✕", #selector(close(_:)), L("Закрыть (Esc)", "Close (Esc)"))
        closeButton.isBordered = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// Groups work only in a regular expression, so only then the replacement field mentions them.
    private func updateReplaceHint() {
        let regex = regexBox.state == .on
        let hint = regex ? L("Замена ($1 или \\1)", "Replace ($1 or \\1)") : L("Заменить на", "Replace with")
        guard replaceField.placeholderString != hint else { return }
        replaceField.placeholderString = hint
        replaceField.toolTip = regex
            ? L("$1 или \\1 — текст первой группы в скобках, $0 — всё совпадение", "$1 or \\1 is the text of the first group in parentheses, $0 is the whole match")
            : nil
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }

    /// A row holds the search field only as long as the field keeps this width; then the options go to rows of their own.
    static let minFieldWidth: CGFloat = 180
    private static let gap: CGFloat = 4
    private static let pad: CGFloat = 6
    private static let closeWidth: CGFloat = 22

    private var optionBoxes: [NSButton] { [caseBox, wordBox, regexBox, specialsBox, selectionBox] }
    /// The width the title needs in the current language.
    private func titleWidth(_ b: NSButton) -> CGFloat { b.fittingSize.width.rounded(.up) + 2 }

    /// Frames of all visible controls and the number of rows for a bar of this width.
    private func arrange(width w: CGFloat) -> (frames: [(NSView, NSRect)], rows: Int) {
        var frames: [(NSView, NSRect)] = []
        var row = 0
        let pad = Self.pad, gap = Self.gap
        func place(_ v: NSView, _ x: CGFloat, _ width: CGFloat) {
            frames.append((v, NSRect(x: x, y: CGFloat(row) * Self.rowHeight + (Self.rowHeight - 22) / 2, width: width, height: 22)))
        }
        /// Left to right from the next row on, as many rows as it takes.
        func placeInOwnRows(_ buttons: [NSButton]) {
            row += 1
            // Closer together, down to `gap`, where that keeps them in one row.
            let free = w - 2 * pad - buttons.reduce(0) { $0 + titleWidth($1) }
            let space = max(gap, min(2 * gap, (free / CGFloat(max(1, buttons.count - 1))).rounded(.down)))
            var x = pad
            for b in buttons {
                let width = titleWidth(b)
                if x > pad, x + width > w - pad { row += 1; x = pad }
                place(b, x, width)
                x += width + space
            }
        }
        /// Right to left; returns the right edge of what is left for the field.
        func placeRight(_ views: [(NSView, CGFloat)], from right: CGFloat) -> CGFloat {
            var x = right
            for (v, width) in views { x -= width; place(v, x, width); x -= gap }
            return x
        }
        let right = w - pad
        let navigation: [(NSView, CGFloat)] = [nextButton, prevButton].map { ($0, max(30, titleWidth($0))) }
        let options = optionBoxes.map { ($0 as NSView, titleWidth($0)) }
        func total(_ v: [(NSView, CGFloat)]) -> CGFloat { v.reduce(0) { $0 + $1.1 + gap } }
        let counterWidth: CGFloat = 150
        let free = w - 2 * pad - Self.closeWidth - gap - total(navigation) - counterWidth - gap
        let inline = free - total(options) >= Self.minFieldWidth
        // The counter gives way to the field in a narrow bar; its tooltip has the whole text.
        let counter = min(counterWidth, max(0, counterWidth + free - 150))
        var x = placeRight([(closeButton, Self.closeWidth)] + (inline ? options.reversed() : []) + navigation + [(countLabel, counter)],
                           from: right)
        place(findField, pad, max(40, x - pad))
        if !inline { placeInOwnRows(optionBoxes) }
        if replaceMode {
            row += 1
            let buttons: [(NSView, CGFloat)] = [(replaceAllButton, titleWidth(replaceAllButton)), (replaceButton, titleWidth(replaceButton))]
            if w - 2 * pad - total(buttons) >= Self.minFieldWidth {
                x = placeRight(buttons, from: right)
                place(replaceField, pad, x - pad)
            } else {
                place(replaceField, pad, max(40, w - 2 * pad))
                placeInOwnRows([replaceButton, replaceAllButton])
            }
        }
        return (frames, row + 1)
    }

    /// Height of the bar when it is `width` wide: a narrow one has more rows.
    func height(forWidth width: CGFloat) -> CGFloat {
        isHidden ? 0 : CGFloat(arrange(width: width).rows) * Self.rowHeight
    }

    override func layout() {
        super.layout()
        for v in [replaceField, replaceButton, replaceAllButton] as [NSView] { v.isHidden = !replaceMode }
        for (v, frame) in arrange(width: bounds.width).frames { v.frame = frame }
        // The window or the side panel changed the width, and with it the number of rows.
        if !isHidden, bounds.height != height(forWidth: bounds.width) { onLayoutChange?() }
    }

    // MARK: Showing

    func show(replace: Bool) { show(replace: replace, takingSelection: true) }

    private func show(replace: Bool, takingSelection: Bool) {
        onNeedsText?()
        let wasHidden = isHidden
        replaceMode = replace || (replaceMode && !wasHidden)
        isHidden = false
        if takingSelection, let tv = editor?.textView {
            let sel = tv.selectedRange()
            // A short selection of one line, or of line breaks only, becomes the pattern; text with line breaks
            // becomes the search scope.
            if sel.length > 0 {
                let selected = tv.text.substring(with: sel)
                let hasBreak = TextCodec.hasLineBreak(selected)
                let onlyBreaks = hasBreak && selected.utf16.allSatisfy { $0 == 0x0A || $0 == 0x0D }
                if sel.length < 500, onlyBreaks || !hasBreak {
                    findField.value = selected
                    // A backslash in the selected text is to be found as it is.
                    if selected.contains("\\") { setSpecials(false) }
                } else if wasHidden, hasBreak {
                    setScope(sel)
                }
            }
        }
        needsLayout = true
        onLayoutChange?()
        window?.makeFirstResponder(replace && !findField.stringValue.isEmpty ? replaceField : findField)
        (window?.firstResponder as? NSTextView)?.selectAll(nil)
        refresh()
    }

    @objc func close(_ sender: Any?) {
        guard !isHidden else { return }
        isHidden = true
        cancelAll()
        editor?.searchHighlight = nil
        onLayoutChange?()
        onLeave?()
    }

    private func setSpecials(_ on: Bool) {
        guard (specialsBox.state == .on) != on else { return }
        specialsBox.state = on ? .on : .off
        onSpecialsChange?(on)
    }

    private func setScope(_ r: NSRange?) {
        scope = r
        selectionBox.state = r == nil ? .off : .on
    }

    // MARK: Search

    /// A regex count, jump or replacement stops after this long without a new match, so `(a+)+$` ends while a long
    /// search that keeps finding goes on. Plain text cannot backtrack like that and has no time limit.
    static func timeLimit(textLength: Int) -> TimeInterval { max(2, Double(textLength) / 4_000_000) }
    /// Tests: a small limit instead of `timeLimit(textLength:)`.
    var timeLimitOverride: TimeInterval?
    /// Highlighting regex matches in the visible text runs on the main thread: after one scan this slow it is off
    /// until the pattern or options change.
    static let highlightLimit: TimeInterval = 0.1
    /// A search first runs in place with this much time; only a slower one copies the text and goes to the background.
    static let inPlaceLimit: TimeInterval = 0.03
    /// Tests: go to the background at once, so that no large text is needed to get there.
    var skipsInPlaceSearch = false

    var options: SearchOptions {
        SearchOptions(caseSensitive: caseBox.state == .on, wholeWord: wordBox.state == .on, regex: regexBox.state == .on,
                      specialCharacters: specialsBox.state == .on)
    }

    /// Current search, or nil (empty or invalid pattern; the field turns red for an invalid regex).
    func makeSearch() -> TextSearch? {
        do {
            let s = try TextSearch(pattern: searchPattern, replacement: replaceField.value, options: options)
            findField.textColor = .textColor
            return s
        } catch {
            findField.textColor = findField.stringValue.isEmpty ? .textColor : .systemRed
            return nil
        }
    }

    private struct Expression: Equatable {
        let pattern: String
        let options: SearchOptions
    }

    private var searchPattern: String { findField.pattern(regex: options.regex) }
    private var expression: Expression { Expression(pattern: searchPattern, options: options) }
    private enum Trouble: Equatable {
        case slowHighlight
        case slowSearch(seconds: Int)
        case tooComplex
    }
    /// The pattern and options that hit a limit: no highlighting or counting until they change.
    private var slowExpression: Expression?
    private var trouble = Trouble.slowHighlight
    var isTooSlow: Bool { slowExpression == expression }

    /// Everything the user asked for. A background result is applied only if the bar still says the same.
    private struct Request: Equatable {
        let expression: Expression
        /// nil for counting and navigation: they do not depend on the replacement.
        let replacement: String?
        let scope: NSRange?
    }

    private func request(for job: Job) -> Request {
        Request(expression: expression, replacement: job == .replace ? replaceField.value : nil, scope: scope)
    }

    private enum Job { case count, navigate, replace }
    private enum Outcome<T> {
        case done(T)
        case failed(Trouble)
        case textChanged
        case requestChanged
    }
    private struct Running {
        let task: Task<Void, Never>
        let budget: SearchBudget
        let request: Request
        let revision: UInt64
    }
    private var jobs: [Job: Running] = [:]
    /// A replacement is searching in the background: the counter shows that instead of the count.
    var isReplacing: Bool { jobs[.replace] != nil }
    /// The counter is still to be updated (tests await it).
    var isCounting: Bool { refreshScheduled || jobs[.count] != nil }
    /// The latest background search (tests await it).
    private(set) var pendingSearch: Task<Void, Never>?
    /// The last problem shown to the user (too slow, text or request changed).
    private(set) var lastMessage: String?

    private var range: NSRange? {
        guard let scope, let tv = editor?.textView else { return nil }
        return NSIntersectionRange(scope, NSRange(location: 0, length: tv.text.length))
    }

    private func cancel(_ job: Job) {
        jobs[job]?.task.cancel()
        jobs[job] = nil
    }

    /// Ends searches whose request or text is no longer current; each still reports its outcome.
    private func stopOutdatedJobs() {
        for (job, running) in jobs
        where running.request != request(for: job) || running.revision != editor?.document.revision {
            running.budget.cancel()
        }
    }

    /// The document does not report unfinished input (a dead key, an input method) that starts or is cancelled as a
    /// change, but it changes the matches.
    @objc private func textEdited(_ n: Notification) {
        guard !isHidden, let storage = n.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
        refresh()
    }

    private func cancelAll() {
        for job in [Job.count, .navigate, .replace] { cancel(job) }
    }

    /// Runs `work` in place with a short budget; if that is not enough, on a snapshot in the background with the
    /// full limit. A background result is dropped if the text or the request changed meanwhile. The text is compared by
    /// `revision`, not `contentVersion`: unfinished input changes the text without the latter.
    @discardableResult
    private func run<T>(_ job: Job, _ search: TextSearch, delay: TimeInterval = 0,
                        _ work: @escaping @Sendable (TextSearch, NSString) -> T,
                        done: @escaping @MainActor (Outcome<T>) -> Void) -> Task<Void, Never>? {
        cancel(job)
        guard let editor else { return nil }
        if delay == 0, !skipsInPlaceSearch {
            var quick = search
            let budget = SearchBudget(seconds: Self.inPlaceLimit)
            quick.budget = budget
            let result = work(quick, editor.textView.text)
            if !budget.isExhausted { done(.done(result)); return nil }
        }
        let document = editor.document
        let asked = request(for: job)
        let revision = document.revision
        // The text the user asked about: taken now, unless the job waits for a pause in typing.
        let now = delay == 0 ? (editor.textView.text.copy() as! NSString) : nil
        let limit = search.options.regex 
            ? timeLimitOverride ?? Self.timeLimit(textLength: editor.textView.text.length) : nil
        let budget = SearchBudget(seconds: limit, clock: .sinceMatch)
        let task = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self, let editor = self.editor, editor.document === document else { return }
            let snapshot = now ?? (editor.textView.text.copy() as! NSString)
            var slow = search
            slow.budget = budget
            let result = await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) { work(slow, snapshot) }.value
            } onCancel: { budget.cancel() }
            guard !Task.isCancelled, self.editor?.document === document else { return }
            self.jobs[job] = nil
            if self.request(for: job) != asked { done(.requestChanged); return }
            // A replacement would end unfinished input, and its end may move line breaks. A count or a jump does not change
            // the text, and a count dropped here would start again and again until the input ends.
            if document.revision != revision || job == .replace && editor.textView.isComposing { done(.textChanged); return }
            switch budget.stopReason {
            case nil: done(.done(result))
            case .timeLimit: done(.failed(.slowSearch(seconds: Int((limit ?? 0).rounded()))))
            case .tooComplex: done(.failed(.tooComplex))
            case .cancelled: done(.requestChanged) // changed and changed back
            }
        }
        jobs[job] = Running(task: task, budget: budget, request: asked, revision: revision)
        pendingSearch = task
        if job == .replace {
            cancel(.count)
            showLabel(L("замена…", "replacing…"))
        }
        return task
    }

    /// Re-highlights and re-counts (debounced to one pass per runloop turn).
    func refresh() {
        updateReplaceHint()
        stopOutdatedJobs()
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshScheduled = false
            self?.refreshNow()
        }
    }

    private func refreshNow() {
        cancel(.count)
        guard !isHidden, let editor else { countLabel.stringValue = ""; return }
        guard let search = makeSearch() else {
            editor.searchHighlight = nil
            showLabel(findField.stringValue.isEmpty ? "" : L("ошибка", "invalid"), problem: !findField.stringValue.isEmpty)
            return
        }
        let expr = expression
        guard slowExpression != expr else {
            editor.searchHighlight = nil
            showTrouble()
            return
        }
        var highlight = search
        if search.options.regex {
            highlight.budget = SearchBudget(seconds: Self.highlightLimit, clock: .perScan) { [weak self] reason in
                Task { @MainActor in self?.markFailed(expr, reason == .tooComplex ? .tooComplex : .slowHighlight) }
            }
        }
        editor.searchHighlight = highlight
        if isReplacing { return } // counted again when it ends

        let tv = editor.textView
        let selection = tv.selectedRange()
        let scope = range
        // While typing in a large text, count only after a pause: the snapshot copy costs milliseconds.
        let large = tv.text.length > 1_000_000
        if large { showLabel("…") }
        run(.count, search, delay: large ? 0.3 : 0, { s, text in s.tally(in: text, range: scope, selection: selection) }) {
            [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .done(let tally): self.showCount(tally.count, current: tally.current)
            case .failed(let trouble): self.markFailed(expr, trouble)
            case .textChanged, .requestChanged: self.refresh()
            }
        }
    }

    /// A search with these pattern and options hit a limit: stop highlighting and counting it.
    private func markFailed(_ expr: Expression, _ trouble: Trouble) {
        guard expression == expr else { return }
        if trouble == .slowHighlight, slowExpression == expr { return }
        slowExpression = expr
        self.trouble = trouble
        cancel(.count)
        editor?.searchHighlight = nil
        showTrouble()
    }

    private func showTrouble() {
        if isReplacing { return }
        switch trouble {
        case .slowHighlight:
            showLabel(Self.tooSlowLabel, problem: true, tip: L(
                "Подсветка совпадений заняла больше 0,1 с. Подсветка и счётчик выключены, пока вы не измените выражение или флажки.",
                "Highlighting matches took longer than 0.1 s. Highlighting and the counter are off until you change the pattern or options."))
        case .slowSearch:
            showLabel(Self.tooSlowLabel, problem: true, tip: Self.message(trouble) + " " + L("Упростите выражение.", "Simplify the pattern."))
        case .tooComplex:
            showLabel(L("⚠︎ сложное выражение", "⚠︎ pattern too complex"), problem: true, tip: Self.message(trouble))
        }
    }

    private static let tooSlowLabel = L("⚠︎ поиск слишком долгий", "⚠︎ search too slow")
    private static let nothingReplaced = L("Ничего не заменено.", "Nothing was replaced.")

    private static func message(_ trouble: Trouble) -> String {
        switch trouble {
        case .slowHighlight: return tooSlowLabel
        case .slowSearch(let seconds):
            return L("Поиск прерван: за \(seconds) с не нашлось новых совпадений.", "The search was stopped: no new matches in \(seconds) s.")
        case .tooComplex:
            return L("Выражение слишком сложное для этого текста.", "The pattern is too complex for this text.")
        }
    }

    /// Why a replacement did not happen.
    private func reportNothingReplaced(_ reason: String) {
        report(reason + " " + Self.nothingReplaced)
        refresh()
    }

    /// What the counter shows (match count, "too slow", "invalid").
    var statusText: String { countLabel.stringValue }
    var statusTip: String? { countLabel.toolTip }

    private func showLabel(_ text: String, problem: Bool = false, tip: String? = nil) {
        countLabel.stringValue = text
        countLabel.textColor = problem ? .systemRed : .secondaryLabelColor
        countLabel.toolTip = tip ?? (text.isEmpty ? nil : text)
    }

    private func showCount(_ n: Int, current: Int?) {
        if n == 0, looksForEscapes {
            // In the counter itself: without the pointer over it the user would not know what to turn on.
            showLabel(L("вкл. «Спецсимволы»", "try “Escapes”", note: "match counter, no matches: names the checkbox of the search bar"),
                      problem: true, tip: L("Нет совпадений. Чтобы \\n, \\r и \\t означали перевод строки и табуляцию, включите «Спецсимволы».",
                                            "No matches. To find line breaks and tabs with \\n, \\r and \\t, turn on “Escapes”."))
        } else if n == 0 {
            showLabel(L("нет совпадений", "no matches"), problem: !findField.stringValue.isEmpty)
        } else {
            showLabel(current.map { "\($0) / \(n)" } ?? "\(n)")
        }
    }

    /// `\n`, `\r` or `\t` is searched as two characters.
    private var looksForEscapes: Bool {
        !options.regex && !options.specialCharacters && ["\\n", "\\r", "\\t"].contains { findField.value.contains($0) }
    }

    /// Reports a search that did not change the text, in the bar and (in a window) as a sheet.
    private func report(_ message: String) {
        lastMessage = message
        NSSound.beep()
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.beginSheetModal(for: window)
    }

    @objc func findNext(_ sender: Any?) { find(forward: true) }
    @objc func findPrevious(_ sender: Any?) { find(forward: false) }

    @discardableResult
    func find(forward: Bool) -> Task<Void, Never>? {
        guard let tv = editor?.textView else { return nil }
        onNeedsText?()
        if isHidden && findField.stringValue.isEmpty { show(replace: false); return nil }
        guard let search = makeSearch() else { NSSound.beep(); return nil }
        let sel = tv.selectedRange()
        return navigate(search, from: forward ? NSMaxRange(sel) : sel.location, forward: forward, incremental: false)
    }

    @discardableResult
    private func navigate(_ search: TextSearch, from location: Int, forward: Bool, incremental: Bool) -> Task<Void, Never>? {
        let scope = range
        let expr = expression
        let origin = editor?.textView.selectedRange()
        return run(.navigate, search, { s, text in
            forward ? s.next(in: text, from: location, range: scope) : s.previous(in: text, before: location, range: scope)
        }) { [weak self] outcome in
            guard let self, let tv = self.editor?.textView else { return }
            switch outcome {
            case .done where tv.selectedRange() != origin:
                break // the caret was moved during the search: leave it there
            case .done(let m?):
                if incremental {
                    tv.collapseMultiSelection()
                    tv.selectMatch(m)
                    tv.scrollRangeToVisible(m)
                } else {
                    self.select(m, in: tv)
                }
            case .done(nil):
                if !incremental { NSSound.beep(); self.refresh() }
            case .failed(let trouble):
                if !incremental { NSSound.beep() }
                self.markFailed(expr, trouble)
            case .textChanged, .requestChanged:
                break
            }
        }
    }

    private func select(_ m: NSRange, in tv: ZTextView) {
        tv.collapseMultiSelection()
        tv.selectMatch(m)
        tv.scrollRangeToVisible(m)
        tv.showFindIndicator(for: m)
        refresh()
    }

    /// Replaces the selected match (if the selection is one) and moves to the next match.
    @objc func replaceOne(_ sender: Any?) { replaceCurrent() }

    @discardableResult
    func replaceCurrent() -> Task<Void, Never>? {
        onNeedsText?()
        guard let tv = editor?.textView, let search = makeSearch() else { NSSound.beep(); return nil }
        let sel = tv.selectedRange()
        let expr = expression
        return run(.replace, search, { s, text in s.replacement(forMatchAt: sel, in: text) }) { [weak self] outcome in
            guard let self, let tv = self.editor?.textView else { return }
            switch outcome {
            case .done(let rep):
                self.refresh()
                guard tv.selectedRange() == sel else { return } // moved during the search: leave it there
                var next: Int?
                if let rep {
                    let n = (rep as NSString).length
                    tv.apply([TextEdit(sel, rep)], selection: [NSRange(location: sel.location + n, length: 0)],
                             actionName: L("Замена", "Replace", context: "undo"), literal: true)
                    if let s = self.scope { self.scope = NSRange(location: s.location, length: max(0, s.length + n - sel.length)) }
                    next = sel.location + n
                }
                // From the end of the replacement, not from the caret: a caret does not stay inside a CRLF, and before
                // the pair it would find the replaced character again.
                if let next, let search = self.makeSearch() {
                    self.navigate(search, from: next, forward: true, incremental: false)
                } else {
                    self.find(forward: true)
                }
            case .failed(let trouble):
                self.markFailed(expr, trouble)
                self.reportNothingReplaced(Self.message(trouble))
            case .textChanged:
                self.reportNothingReplaced(L("Текст изменился во время поиска.", "The text changed during the search."))
            case .requestChanged:
                self.reportNothingReplaced(L("Запрос изменился во время поиска.", "The search settings changed during the search."))
            }
        }
    }

    /// Replaces every match (in the selection scope, if set) as one undo step: all of them or, if the search hits
    /// a limit or the text or request changes meanwhile, none. The caret stays at its text and the top row in its place.
    @objc func replaceAll(_ sender: Any?) { startReplaceAll() }

    @discardableResult
    func startReplaceAll() -> Task<Void, Never>? {
        onNeedsText?()
        guard editor != nil, let search = makeSearch() else { NSSound.beep(); return nil }
        let scope = range
        let expr = expression
        return run(.replace, search, { s, text in s.replaceAll(in: text, range: scope) }) { [weak self] outcome in
            guard let self, let editor = self.editor else { return }
            let tv = editor.textView
            switch outcome {
            case .done(let result):
                guard let edit = result.edit else { NSSound.beep(); self.refresh(); return }
                tv.collapseMultiSelection()
                let caret = result.places.moved(tv.selectedRange().location)
                let top = editor.topRow().map { (offset: result.places.moved($0.offset), dy: $0.dy) }
                tv.apply([edit], selection: [NSRange(location: caret, length: 0)],
                         actionName: L("Заменить все", "Replace All"), scrolls: false, literal: true)
                if let top {
                    // The next layouts check it too: they correct the heights of the changed text.
                    tv.topToPutBack = TopRow(offset: top.offset, dy: top.dy, isRestored: false)
                    editor.putTopBack()
                }
                if let s = self.scope { self.scope = NSRange(location: s.location, length: max(0, s.length + edit.delta)) }
                self.refresh()
                self.showLabel(L("заменено: \(result.count)", "replaced: \(result.count)"))
            case .failed(let trouble):
                self.markFailed(expr, trouble)
                self.reportNothingReplaced(Self.message(trouble))
            case .textChanged:
                self.reportNothingReplaced(L("Текст изменился во время поиска.", "The text changed during the search."))
            case .requestChanged:
                self.reportNothingReplaced(L("Запрос изменился во время поиска.", "The search settings changed during the search."))
            }
        }
    }

    /// Opens the bar with a search moved over from the regex editor (FR-32).
    func load(pattern: String, replacement: String, caseSensitive: Bool) {
        show(replace: true, takingSelection: false)
        findField.value = pattern
        // Where a label would change what the expression means, the breaks stay as they are.
        if findField.pattern(regex: true) != pattern { findField.stringValue = pattern }
        replaceField.value = replacement
        regexBox.state = .on
        wordBox.state = .off
        caseBox.state = caseSensitive ? .on : .off
        setScope(nil)
        refresh()
    }

    func useSelectionForFind() {
        guard let tv = editor?.textView else { return }
        onNeedsText?()
        let sel = tv.selectedRange()
        guard sel.length > 0 else { return }
        findField.value = tv.text.substring(with: sel)
        regexBox.state = .off
        setSpecials(false)
        refresh()
    }

    @objc private func optionChanged(_ sender: NSButton) {
        if sender === specialsBox { onSpecialsChange?(sender.state == .on) }
        if sender === selectionBox {
            if sender.state == .on, let tv = editor?.textView, tv.selectedRange().length > 0 {
                setScope(tv.selectedRange())
            } else {
                setScope(nil)
            }
        }
        refresh()
    }

    // MARK: NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        refresh()
        // Incremental search: jump to the first match from the caret while typing the pattern.
        if (obj.object as? NSTextField) === findField { onNeedsText?() }
        if (obj.object as? NSTextField) === findField, let tv = editor?.textView, let search = makeSearch(),
           tv.text.length < 20_000_000, !isTooSlow {
            navigate(search, from: tv.selectedRange().location, forward: true, incremental: true)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.insertNewline(_:)):
            let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
            if control === replaceField, !shift { replaceOne(nil) } else { find(forward: !shift) }
            return true
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            find(forward: false)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            close(nil)
            return true
        default:
            return false
        }
    }
}
