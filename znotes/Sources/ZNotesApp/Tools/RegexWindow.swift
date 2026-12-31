import AppKit
import ZNotesCore

/// Fields of the regex editor, kept between launches in `regex-editor.json` (FR-34).
struct RegexEditorState: Codable, Equatable {
    var pattern = ""
    var replacement = ""
    var testText = ""
    var ignoreCase = false
    var multiline = true
    var dotAll = false
    var extended = false

    var flags: RegexFlags {
        var f: RegexFlags = []
        if ignoreCase { f.insert(.ignoreCase) }
        if multiline { f.insert(.multiline) }
        if dotAll { f.insert(.dotAll) }
        if extended { f.insert(.extended) }
        return f
    }

    static var fileURL: URL { AppPaths.supportDirectory.appendingPathComponent("regex-editor.json") }

    init() {}

    init(from decoder: Decoder) throws {
        // Every field is optional, so a file from another version still opens.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pattern = try c.decodeIfPresent(String.self, forKey: .pattern) ?? ""
        replacement = try c.decodeIfPresent(String.self, forKey: .replacement) ?? ""
        testText = try c.decodeIfPresent(String.self, forKey: .testText) ?? ""
        ignoreCase = try c.decodeIfPresent(Bool.self, forKey: .ignoreCase) ?? false
        multiline = try c.decodeIfPresent(Bool.self, forKey: .multiline) ?? true
        dotAll = try c.decodeIfPresent(Bool.self, forKey: .dotAll) ?? false
        extended = try c.decodeIfPresent(Bool.self, forKey: .extended) ?? false
    }

    static func load(from url: URL = fileURL) -> RegexEditorState {
        guard let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return s
    }

    func save(to url: URL = fileURL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try AtomicFile.write(data, to: url, fullSync: false)
        } catch {
            NSLog("znotes: regex editor state not saved: \(error.localizedDescription)")
        }
    }
}

/// Regex editor (Search › Regular Expression Editor, ⌃⌘R): pattern, flags, test text and replacement; matches with
/// groups, a clear reason for an invalid pattern, the replacement preview, and moving the search to the find bar.
/// One window per app. Matching runs off the main thread and stops after 2 s (FR-33).
final class RegexWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, NSTextViewDelegate,
    NSTableViewDataSource, NSTableViewDelegate
{
    private static var instance: RegexWindowController?

    /// Opens (or brings forward) the regex editor; `source` is the window whose editor and find bar it works with.
    @discardableResult
    static func show(from source: MainWindowController?) -> RegexWindowController {
        let wc = instance ?? RegexWindowController(stateURL: RegexEditorState.fileURL)
        instance = wc
        if let source { wc.source = source }
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        wc.window?.makeFirstResponder(wc.patternField)
        return wc
    }

    static var current: RegexWindowController? { instance }

    weak var source: MainWindowController?
    let stateURL: URL

    let patternField: NSTextField = PieceField()
    let replacementField: NSTextField = PieceField()
    let ignoreCaseBox = NSButton(checkboxWithTitle: L("Без учёта регистра", "Ignore case"), target: nil, action: nil)
    let multilineBox = NSButton(checkboxWithTitle: L("^ и $ по строкам", "^ and $ per line"), target: nil, action: nil)
    let dotAllBox = NSButton(checkboxWithTitle: L("Точка включает перевод строки", "Dot matches line breaks"), target: nil, action: nil)
    let extendedBox = NSButton(checkboxWithTitle: L("Свободная запись", "Free spacing"), target: nil, action: nil)
    let statusLabel = NSTextField(wrappingLabelWithString: "")
    let testView = PlainTextView.inPieces()
    let previewView: NSTextView = PlainTextView.inPieces()
    let table = NSTableView()
    private var cheatSheetButton: NSButton!
    private(set) var takeSelectionButton: NSButton!
    private(set) var moveToFindButton: NSButton!

    /// What the window shows now.
    private(set) var evaluation: RegexEvaluation = .empty
    /// The running evaluation (tests await it).
    private(set) var pendingEvaluation: Task<Void, Never>?
    private var generation = 0
    /// The generation whose result is shown.
    private var shownGeneration = 0
    /// The window shows the result for its fields (end-to-end tests wait for it).
    var isUpToDate: Bool { !evaluationScheduled && shownGeneration == generation }
    private var evaluationScheduled = false
    /// The fields the latest evaluation took.
    private var evaluatedState = RegexEditorState()
    private var saveTask: Task<Void, Never>?
    private var rows: [RegexMatch] = []
    private var groupNames: [Int: String] = [:]
    private var groupCount = 0

    init(stateURL: URL) {
        self.stateURL = stateURL
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        window.title = L("Редактор регулярных выражений", "Regular Expression Editor")
        window.minSize = NSSize(width: 560, height: 480)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("znotes.regexEditor")
        if !window.setFrameUsingName("znotes.regexEditor") { window.center() }
        super.init(window: window)
        window.delegate = self
        build()
        apply(RegexEditorState.load(from: stateURL))
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillTerminate), name: NSApplication.willTerminateNotification, object: nil)
        // TextKit 2 changes the text on undo and redo without `textDidChange`. The test text and the field editors
        // have different undo managers, so every one is observed.
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(historyChanged), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Fields

    var state: RegexEditorState {
        var s = RegexEditorState()
        s.pattern = patternField.stringValue
        s.replacement = replacementField.stringValue
        s.testText = testView.string
        s.ignoreCase = ignoreCaseBox.state == .on
        s.multiline = multilineBox.state == .on
        s.dotAll = dotAllBox.state == .on
        s.extended = extendedBox.state == .on
        return s
    }

    func apply(_ s: RegexEditorState) {
        patternField.stringValue = s.pattern
        replacementField.stringValue = s.replacement
        testView.string = s.testText
        ignoreCaseBox.state = s.ignoreCase ? .on : .off
        multilineBox.state = s.multiline ? .on : .off
        dotAllBox.state = s.dotAll ? .on : .off
        extendedBox.state = s.extended ? .on : .off
        fieldsChanged(save: false)
    }

    /// Something the user edits changed: re-evaluate and, after a pause, save.
    private func fieldsChanged(save: Bool = true) {
        scheduleEvaluation()
        if save { scheduleSave() }
    }

    /// An undo or redo anywhere in the app: only one that changed the fields counts.
    @objc private func historyChanged() {
        if state != evaluatedState { fieldsChanged() }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        state.save(to: stateURL)
    }

    @objc private func appWillTerminate() { saveNow() }

    override func showWindow(_ sender: Any?) {
        // Closing the window cancels a running search, so reopening it starts over.
        if window?.isVisible != true { scheduleEvaluation() }
        super.showWindow(sender)
    }

    func windowWillClose(_ notification: Notification) {
        saveNow()
        cancelEvaluation()
    }

    // MARK: Evaluation

    private func scheduleEvaluation() {
        guard !evaluationScheduled else { return }
        evaluationScheduled = true
        DispatchQueue.main.async { [weak self] in
            // An explicit evaluateNow() in between already took the latest fields.
            guard let self, self.evaluationScheduled else { return }
            self.evaluateNow()
        }
    }

    private func cancelEvaluation() {
        generation += 1
        pendingEvaluation?.cancel()
        pendingEvaluation = nil
    }

    /// Starts evaluating the current fields; a newer input cancels the running evaluation.
    @discardableResult
    func evaluateNow() -> Task<Void, Never> {
        evaluationScheduled = false
        cancelEvaluation()
        let invocation = generation
        let s = state
        evaluatedState = s
        let worker = Task.detached(priority: .userInitiated) {
            RegexEvaluator.evaluate(pattern: s.pattern, flags: s.flags, text: s.testText, replacement: s.replacement,
                                    isCancelled: { Task.isCancelled })
        }
        let busy = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self, self.generation == invocation else { return }
            self.showStatus(L("Поиск…", "Searching…"))
        }
        let task = Task { [weak self] in
            let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            busy.cancel()
            guard let self, self.generation == invocation, result != .cancelled else { return }
            self.show(result)
            self.shownGeneration = invocation
        }
        pendingEvaluation = task
        return task
    }

    private func show(_ e: RegexEvaluation) {
        evaluation = e
        var highlight: [NSRange] = []
        var preview = ""
        switch e {
        case .empty, .cancelled:
            rows = []
            showStatus("")
        case .invalid(let d):
            rows = []
            showStatus(Self.message(for: d), problem: true)
        case .finished(let r):
            rows = r.matches
            groupNames = r.groupNames
            groupCount = r.groupCount
            highlight = r.ranges
            preview = r.preview ?? ""
            if r.total == 0 {
                showStatus(L("Нет совпадений", "No matches"))
            } else if r.total > r.matches.count {
                showStatus(L("Показаны первые \(Self.number(r.matches.count)) из \(Self.number(r.total))",
                             "Showing the first \(Self.number(r.matches.count)) of \(Self.number(r.total))"))
            } else {
                showStatus(L("Совпадений: \(Self.number(r.total))", "Matches: \(Self.number(r.total))"))
            }
        case .interrupted(let partial):
            rows = partial
            highlight = partial.map(\.range).filter { $0.length > 0 }
            showStatus(L("⚠︎ Поиск прерван через 2 с: выражение выполняется слишком долго. В таблице — найденное до прерывания.",
                         "⚠︎ The search was stopped after 2 s: the pattern is too slow. The table shows what was found before that."),
                       problem: true)
        case .tooComplex(let partial):
            rows = partial
            highlight = partial.map(\.range).filter { $0.length > 0 }
            showStatus(L("⚠︎ Выражение слишком сложное для этого текста, поиск оборвался. В таблице — найденное до этого.",
                         "⚠︎ The pattern is too complex for this text and the search broke off. The table shows what was found before that."),
                       problem: true)
        }
        if case .finished = e {} else { groupNames = [:]; groupCount = rows.first?.groups.count ?? 0 }
        rebuildColumns()
        table.reloadData()
        highlightMatches(highlight)
        previewView.string = preview
    }

    private func showStatus(_ text: String, problem: Bool = false) {
        statusLabel.stringValue = text
        statusLabel.textColor = problem ? .systemRed : .secondaryLabelColor
    }

    private static func number(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = L10n.locale
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    /// The reason and place of an invalid pattern, as text (not only colour).
    static func message(for d: RegexDiagnostic?) -> String {
        guard let d else { return L("⚠︎ Выражение недопустимо.", "⚠︎ Invalid pattern.") }
        let reason: String
        switch d.problem {
        case .unclosedGroup: reason = L("Не закрыта скобка «(».", "Unclosed parenthesis “(”.")
        case .unclosedClass: reason = L("Не закрыт класс символов «[».", "Unclosed character class “[”.")
        case .unmatchedClosingParen: reason = L("Лишняя закрывающая скобка «)».", "Unmatched closing parenthesis “)”.")
        case .nothingToRepeat:
            reason = L("Повторитель без элемента: перед *, +, ? или {…} нечего повторять.",
                       "Quantifier without an element: nothing to repeat before *, +, ? or {…}.")
        case .missingGroup: reason = L("Ссылка на несуществующую группу.", "Reference to a group that does not exist.")
        case .duplicateGroupName: reason = L("Имя группы уже занято.", "Duplicate group name.")
        case .invalidGroupName: reason = L("Неверное имя группы.", "Invalid group name.")
        case .badEscape: reason = L("Неизвестная последовательность с «\\».", "Unknown escape sequence.")
        case .badProperty: reason = L("Неверное свойство Unicode в \\p{…}.", "Invalid Unicode property in \\p{…}.")
        case .badInterval: reason = L("Ошибка в повторителе {min,max}.", "Invalid {min,max} quantifier.")
        case .maxLessThanMin: reason = L("В {min,max} максимум меньше минимума.", "In {min,max} the maximum is less than the minimum.")
        case .unboundedLookBehind: reason = L("Просмотр назад должен иметь ограниченную длину.", "Look-behind must have a bounded length.")
        case .invalidRange: reason = L("В диапазоне [x-y] x больше y.", "In the range [x-y], x is greater than y.")
        case .numberTooBig: reason = L("Слишком большое число.", "Number too large.")
        case .invalidFlag: reason = L("Неверный флаг (?…) или незакрытая группа.", "Invalid (?…) flag or unclosed group.")
        case .unsupported: reason = L("Эта конструкция не поддерживается.", "This construct is not supported.")
        case .syntax: reason = L("Синтаксическая ошибка.", "Syntax error.")
        }
        return d.line > 1
            ? L("⚠︎ \(reason) (строка \(d.line), позиция \(d.column))", "⚠︎ \(reason) (line \(d.line), column \(d.column))")
            : L("⚠︎ \(reason) (позиция \(d.column))", "⚠︎ \(reason) (position \(d.column))")
    }

    private func highlightMatches(_ ranges: [NSRange]) {
        guard let storage = testView.textStorage else { return }
        let full = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.removeAttribute(.backgroundColor, range: full)
        for (i, r) in ranges.enumerated() where NSMaxRange(r) <= storage.length {
            // Two tints, so neighbouring matches stay apart.
            storage.addAttribute(.backgroundColor, value: i % 2 == 0 ? Self.matchTint : Self.altMatchTint, range: r)
        }
        storage.endEditing()
        testView.typingAttributes = Self.textAttributes
    }

    static let matchTint = NSColor.systemYellow.withAlphaComponent(0.45)
    static let altMatchTint = NSColor.systemOrange.withAlphaComponent(0.35)
    static var textAttributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.textColor]
    }

    // MARK: Actions

    /// The main window to work with: the one that opened the editor, else the frontmost one.
    private var target: MainWindowController? {
        source ?? NSApp.orderedWindows.lazy.compactMap { $0.windowController as? MainWindowController }.first
    }
    /// Set instead of a main window (tests drive an editor and a find bar without the app).
    var editorOverride: EditorController?
    var findBarOverride: FindBar?
    private var sourceEditor: EditorController? { editorOverride ?? target?.activeDocument?.editor }
    private var sourceFindBar: FindBar? { findBarOverride ?? target?.findBar }

    /// FR-32: copies the editor's selection into the test text (one undo step in the test text).
    @objc func takeSelection(_ sender: Any?) {
        guard let tv = sourceEditor?.textView else { NSSound.beep(); return }
        let sel = tv.selectedRange()
        guard sel.length > 0 else {
            showStatus(L("⚠︎ В редакторе ничего не выделено.", "⚠︎ Nothing is selected in the editor."), problem: true)
            NSSound.beep()
            return
        }
        let text = tv.text.substring(with: sel)
        let all = NSRange(location: 0, length: (testView.string as NSString).length)
        if testView.shouldChangeText(in: all, replacementString: text) {
            testView.textStorage?.replaceCharacters(in: all, with: NSAttributedString(string: text, attributes: Self.textAttributes))
            testView.didChangeText()
        }
        fieldsChanged()
    }

    /// FR-32: opens the find bar of the main window with the same pattern, replacement and flags.
    @objc func moveToFind(_ sender: Any?) {
        guard let bar = sourceFindBar, !patternField.stringValue.isEmpty else { NSSound.beep(); return }
        let s = state
        let t = s.flags.findBarPattern(s.pattern)
        if findBarOverride == nil { target?.window?.makeKeyAndOrderFront(nil) }
        bar.load(pattern: t.pattern, replacement: s.replacement, caseSensitive: t.caseSensitive)
    }

    @objc private func flagChanged(_ sender: NSButton) { fieldsChanged() }

    @objc private func showCheatSheet(_ sender: NSButton) {
        let label = NSTextField(labelWithString: Self.cheatSheet)
        label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        let vc = NSViewController()
        let view = NSView()
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10),
        ])
        vc.view = view
        let popover = NSPopover()
        popover.contentViewController = vc
        popover.behavior = .transient
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    /// FR-35: a short syntax reference.
    static var cheatSheet: String {
        L("""
        .            любой символ          \\d \\w \\s   цифра, буква, пробел
        [abc] [^a]   класс, исключение      [a-z]       диапазон
        ^ $          начало и конец строки  \\b          граница слова
        * + ?        0+, 1+, 0–1 раз        {n} {n,m}   ровно n, от n до m
        *? +?        ленивый повтор         a|b         или
        (…)          группа                 (?:…)       без захвата
        (?<имя>…)    именованная группа     \\1 \\k<имя>  ссылка на группу
        (?=…) (?!…)  просмотр вперёд        (?<=…) (?<!…)  назад
        (?i) (?s) (?x) (?m)                 флаги внутри выражения
        Замена: $1 или \\1 — группа, $0 — всё совпадение, \\n, \\r, \\t — LF, CR, табуляция
        """, """
        .            any character          \\d \\w \\s   digit, word, space
        [abc] [^a]   class, negated         [a-z]       range
        ^ $          line start and end     \\b          word boundary
        * + ?        0+, 1+, 0–1 times      {n} {n,m}   exactly n, n to m
        *? +?        lazy repeat            a|b         or
        (…)          group                  (?:…)       non-capturing
        (?<name>…)   named group            \\1 \\k<name> back-reference
        (?=…) (?!…)  look-ahead             (?<=…) (?<!…)  look-behind
        (?i) (?s) (?x) (?m)                 inline flags
        Replacement: $1 or \\1 — group, $0 — whole match, \\n, \\r, \\t — LF, CR, tab
        """)
    }

    // MARK: Layout

    private func build() {
        guard let content = window?.contentView else { return }
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        for f in [patternField, replacementField] {
            f.font = mono
            f.delegate = self
            f.usesSingleLineMode = true
            f.cell?.isScrollable = true
            f.lineBreakMode = .byClipping
        }
        patternField.placeholderString = L("Выражение, например (\\w+)=(\\d+)", "Pattern, e.g. (\\w+)=(\\d+)")
        replacementField.placeholderString = L("Замена: $1, \\1 — группы", "Replacement: $1, \\1 — groups")
        patternField.setAccessibilityLabel(L("Выражение", "Pattern"))
        replacementField.setAccessibilityLabel(L("Замена", "Replacement"))
        for b in [ignoreCaseBox, multilineBox, dotAllBox, extendedBox] {
            b.target = self
            b.action = #selector(flagChanged(_:))
            b.font = .systemFont(ofSize: 11)
        }
        ignoreCaseBox.toolTip = "(?i)"
        multilineBox.toolTip = "(?m)"
        dotAllBox.toolTip = "(?s)"
        extendedBox.toolTip = L("(?x): пробелы не учитываются, # начинает комментарий", "(?x): whitespace is ignored, # starts a comment")
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setAccessibilityRole(.staticText)

        let note = NSTextField(wrappingLabelWithString: L(
            "Синтаксис ICU, как в поиске znotes. Местами отличается от JS, Python и Go: например, именованная группа — (?<имя>…), группа в замене — $1 или \\1.",
            "ICU syntax, as in znotes search. It differs from JS, Python and Go in places: e.g. a named group is (?<name>…), a group in the replacement is $1 or \\1."))
        note.font = .systemFont(ofSize: 11)
        note.textColor = .tertiaryLabelColor

        cheatSheetButton = NSButton(title: L("Шпаргалка", "Cheat Sheet"), target: self, action: #selector(showCheatSheet(_:)))
        takeSelectionButton = NSButton(title: L("Взять выделенное", "Use Selection"), target: self, action: #selector(takeSelection(_:)))
        takeSelectionButton.toolTip = L("Скопировать выделенный в редакторе текст в тестовый", "Copy the editor's selection into the test text")
        moveToFindButton = NSButton(title: L("Перенести в поиск", "Move to Find"), target: self, action: #selector(moveToFind(_:)))
        moveToFindButton.toolTip = L("Открыть поиск во вкладке с тем же выражением, заменой и флагами",
                                     "Open the tab's find bar with the same pattern, replacement and flags")
        for b in [cheatSheetButton!, takeSelectionButton!, moveToFindButton!] {
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
        }

        for (tv, editable) in [(testView, true), (previewView, false)] {
            tv.isRichText = false
            tv.importsGraphics = false
            tv.allowsUndo = editable
            tv.isEditable = editable
            tv.font = mono
            tv.typingAttributes = Self.textAttributes
            tv.isAutomaticQuoteSubstitutionEnabled = false
            tv.isAutomaticDashSubstitutionEnabled = false
            tv.isAutomaticTextReplacementEnabled = false
            tv.isAutomaticSpellingCorrectionEnabled = false
            tv.isContinuousSpellCheckingEnabled = false
            tv.textContainerInset = NSSize(width: 4, height: 4)
            tv.isVerticallyResizable = true
            tv.autoresizingMask = [.width]
            tv.textContainer?.widthTracksTextView = true
        }
        testView.delegate = self
        testView.setAccessibilityLabel(L("Тестовый текст", "Test text"))
        previewView.setAccessibilityLabel(L("Предпросмотр замены", "Replacement preview"))

        table.headerView = NSTableHeaderView()
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = false
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 18
        rebuildColumns()

        func scroll(_ v: NSView) -> NSScrollView {
            let s = NSScrollView()
            s.hasVerticalScroller = true
            s.borderType = .bezelBorder
            s.documentView = v
            return s
        }
        func titled(_ title: String, _ view: NSView, accessory: NSView? = nil) -> NSView {
            let label = NSTextField(labelWithString: title)
            label.font = .boldSystemFont(ofSize: 11)
            let header = NSStackView(views: [label, NSView()] + (accessory.map { [$0] } ?? []))
            header.orientation = .horizontal
            let stack = NSStackView(views: [header, view])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 4
            header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            view.setContentHuggingPriority(.defaultLow, for: .vertical)
            return stack
        }

        let split = NSSplitView()
        split.isVertical = false
        split.dividerStyle = .thin
        split.addArrangedSubview(titled(L("Тестовый текст", "Test text"), scroll(testView), accessory: takeSelectionButton))
        split.addArrangedSubview(titled(L("Совпадения", "Matches"), scroll(table)))
        split.addArrangedSubview(titled(L("Предпросмотр замены", "Replacement preview"), scroll(previewView)))

        let patternRow = NSStackView(views: [patternField, cheatSheetButton])
        let flagsRow = NSStackView(views: [ignoreCaseBox, multilineBox, dotAllBox, extendedBox])
        flagsRow.spacing = 12
        let replaceRow = NSStackView(views: [replacementField, moveToFindButton])
        for row in [patternRow, replaceRow] {
            row.orientation = .horizontal
            row.spacing = 8
        }
        patternField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        replacementField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let root = NSStackView(views: [patternRow, flagsRow, statusLabel, note, replaceRow, split])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            split.heightAnchor.constraint(greaterThanOrEqualToConstant: 300),
        ])
        for v in [patternRow, statusLabel, note, replaceRow, split] {
            v.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24).isActive = true
        }
        split.setContentHuggingPriority(.defaultLow, for: .vertical)
    }

    // MARK: Table

    private func rebuildColumns() {
        let wanted = ["index", "range", "text"] + (0..<groupCount).map { "g\($0 + 1)" }
        if table.tableColumns.map(\.identifier.rawValue) == wanted { return }
        table.tableColumns.forEach(table.removeTableColumn)
        for id in wanted {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            switch id {
            case "index": c.title = "#"; c.width = 50
            case "range": c.title = L("Позиция", "Position"); c.width = 90
            case "text": c.title = L("Совпадение", "Match", note: "column of the table: the matched text"); c.width = 200
            default:
                let n = Int(id.dropFirst())!
                c.title = groupNames[n].map { "\(n) ‹\($0)›" } ?? L("Группа \(n)", "Group \(n)")
                c.width = 130
            }
            table.addTableColumn(c)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    /// Cell text: match text in «», an empty match as ∅, a group that did not take part as —.
    func cellText(row: Int, column id: String) -> String {
        let m = rows[row]
        let text = testView.string as NSString
        func excerpt(_ r: NSRange) -> String {
            guard NSMaxRange(r) <= text.length else { return "" }
            if r.length == 0 { return L("∅ пусто", "∅ empty") }
            var s = text.substring(with: NSRange(location: r.location, length: min(r.length, 200)))
            if r.length > 200 { s += "…" }
            // One sign for every break, a CRLF too. By UTF-16: "\r\n" is one Swift Character.
            for mark in ["\r\n", "\r", "\n"] { s = s.replacingOccurrences(of: mark, with: "⏎", options: .literal) }
            return "«" + s.replacingOccurrences(of: "\t", with: "⇥") + "»"
        }
        switch id {
        case "index": return "\(row + 1)"
        case "range": return "\(m.range.location)–\(NSMaxRange(m.range))"
        case "text": return excerpt(m.range)
        default:
            let n = Int(id.dropFirst())!
            guard n - 1 < m.groups.count else { return "" }
            return m.groups[n - 1].map(excerpt) ?? L("— не участвовала", "— not matched")
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier.rawValue else { return nil }
        let cellID = NSUserInterfaceItemIdentifier("cell")
        let cell = tableView.makeView(withIdentifier: cellID, owner: self) as? NSTextField ?? {
            let f = NSTextField(labelWithString: "")
            f.identifier = cellID
            f.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            f.lineBreakMode = .byTruncatingTail
            return f
        }()
        cell.stringValue = cellText(row: row, column: id)
        cell.textColor = id.hasPrefix("g") && rows[row].groups[Int(id.dropFirst())! - 1] == nil ? .tertiaryLabelColor : .labelColor
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        guard row >= 0, row < rows.count, NSMaxRange(rows[row].range) <= (testView.string as NSString).length else { return }
        testView.setSelectedRange(rows[row].range)
        testView.scrollRangeToVisible(rows[row].range)
    }

    // MARK: Delegates

    func controlTextDidChange(_ obj: Notification) { fieldsChanged() }

    func textDidChange(_ notification: Notification) { fieldsChanged() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.cancelOperation(_:)) { window?.performClose(nil); return true }
        return false
    }
}
