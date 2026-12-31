import AppKit
import CSoftText
import ZNotesCore
import ZNotesPlugins

/// Tells TextKit exactly which characters an edit replaced. The storage's edited range also covers the moved boundaries
/// of a very long line, and TextKit puts the caret at the end of the edited range: thousands of characters away.
final class SoftContentStorage: NSTextContentStorage {
    override func processEditing(for textStorage: NSTextStorage, edited editMask: NSTextStorageEditActions, range newCharRange: NSRange,
                                 changeInLength delta: Int, invalidatedRange invalidatedCharRange: NSRange) {
        var exact = newCharRange
        if editMask.contains(.editedCharacters), let soft = textStorage as? ZSoftTextStorage { exact = soft.editedCharacterRange }
        super.processEditing(for: textStorage, edited: editMask, range: exact, changeInLength: delta,
                             invalidatedRange: NSUnionRange(newCharRange, invalidatedCharRange))
    }
}

/// One tab's editor: TextKit 2 text view, line-number gutter, invisibles, syntax/bracket/match highlighting.
final class EditorController: NSObject, NSTextViewDelegate, NSTextLayoutManagerDelegate, NSTextStorageDelegate {
    unowned let document: Document
    let scrollView: NSScrollView
    let textView: ZTextView
    let lineIndex = LineIndex()
    let ruler: LineNumberRuler
    let decorations: EditorDecorations
    private var suppressChanges = false
    /// Undo or redo has changed the characters, and the text view has not reported it yet.
    private var unreportedHistoryChange = false
    /// Font choice the text is currently laid out with (`Document.showsMonospaced`).
    private var typographyMonospaced = true
    private(set) var settings: AppSettings
    private(set) var highlighter: SyntaxHighlighter?
    /// The same without colors, made when first asked for in a tab that has none.
    private var uncolored: SyntaxHighlighter?
    /// Knows the strings and comments of the text (autocomplete).
    var scanner: SyntaxHighlighter? {
        if let highlighter { return highlighter }
        if uncolored?.language.id != document.language?.id { uncolored = document.language.map(SyntaxHighlighter.init) }
        return uncolored
    }
    private(set) lazy var jsonDiagnostics = MainActor.assumeIsolated { JSONDiagnostics(editor: self) }
    /// Find-bar matches to highlight (set by the find bar; nil when it is closed).
    var searchHighlight: TextSearch? { didSet { matchedRange = nil; scheduleHighlighting() } }
    private var bracketPair: (Int, Int)?
    /// Shared with this editor's layout fragments: they draw invisibles only while it is on.
    private let invisiblesFlag = InvisiblesFlag()
    /// Shared with the layout fragments, too: they draw the background of the matches.
    private let matchList = MatchList()
    var invisiblesShown: Bool { invisiblesFlag.on }
    /// Indent in effect for this tab (see `Document.effectiveIndent`).
    private(set) var indent: IndentStyle = .spaces(4)
    var onSelectionChange: (() -> Void)?
    var onScroll: (() -> Void)?
    /// The text is shown in the other one of the two fonts.
    var onFontSwitch: (() -> Void)?
    /// Every change of the characters: range before the edit and the inserted text (plugins' TEXT_CHANGED).
    var onTextEdited: ((NSRange, String) -> Void)?
    /// Before every change of the characters: the range and the length of its replacement. The text is still the old one.
    var willReplaceText: ((NSRange, Int) -> Void)?

    init(document: Document, text: String, settings: AppSettings) {
        self.document = document
        self.settings = settings
        scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true

        // TextKit 2 stack.
        let contentStorage = SoftContentStorage()
        let storage = ZSoftTextStorage()
        contentStorage.textStorage = storage // divides very long lines for TextKit
        let layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 800, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.textContainer = container
        textView = ZTextView(frame: scrollView.contentView.bounds, textContainer: container)
        ruler = LineNumberRuler(scrollView: scrollView, orientation: .verticalRuler)
        decorations = EditorDecorations(textView: textView, document: document, lines: lineIndex)
        super.init()
        decorations.editor = self
        textView.decorations = decorations
        layoutManager.delegate = self
        contentStorage.delegate = self

        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isRichText = false
        textView.importsGraphics = false
        textView.usesRuler = false
        textView.allowsUndo = true
        textView.usesFindBar = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textContainerInset = NSSize(width: 0, height: 6) // the width: `fitMargin`
        textView.fitMargin()
        textView.drawsBackground = true
        textView.lineIndex = lineIndex
        textView.lineEnding = document.lineEnding
        textView.delegate = self
        textView.textStorage?.delegate = self

        NotificationCenter.default.addObserver(self, selector: #selector(storageEdited(_:)),
                                               name: NSTextStorage.didProcessEditingNotification, object: textView.textStorage)
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(historyChanged), name: name, object: document.undoManager)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(applySelectionColor),
                                               name: NSColor.systemColorsDidChangeNotification, object: nil)
        applyColors()
        applyTypography()
        textView.string = text // `storageEdited` indexes its lines: a second pass over a large file is noticeable
        storage.willReplaceCharacters = { [weak self] range, length in self?.willReplaceText?(range, length) }

        scrollView.documentView = textView
        ruler.clientView = textView
        ruler.lineIndex = lineIndex
        scrollView.verticalRulerView = ruler
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(visibleWidthChanged),
                                               name: NSView.frameDidChangeNotification, object: scrollView.contentView)
        forgetRestoredScrollWhenUserScrolls()
        textView.onMultiSelectionChange = { [weak self] in
            self?.decorations.selectionChanged()
            self?.onSelectionChange?()
        }
        decorations.selectionChanged()
        textView.beforeWrapWidthChange = { [weak self] in self?.textWidthWillChange() }
        textView.afterWrapWidthChange = { [weak self] in self?.putTopBack() }
        textView.afterLayoutOfSameWidth = { [weak self] in self?.keepTopInPlace() }
        apply(settings: settings, initial: true)
        invalidateHighlights()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    /// The chosen font of the settings, or the system one when none is chosen or the chosen one is not installed.
    static func font(_ settings: AppSettings, monospaced: Bool = true) -> NSFont {
        let size = CGFloat(settings.fontSize)
        let name = monospaced ? settings.fontName : settings.textFontName
        if let usable = FontSettings.usableName(name, isInstalled: { NSFont(name: $0, size: size) != nil }),
           let f = NSFont(name: usable, size: size) { return f }
        return monospaced ? .monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size)
    }

    // MARK: Settings

    /// Settings that came while the tab was hidden: laying out text nobody sees makes the visible tab slow.
    private var pendingSettings: AppSettings?

    /// The width of the text in these settings; nil: it is not limited. Lines that do not wrap have no column.
    private func columnLimit(_ s: AppSettings) -> TextColumn.Limit? {
        guard document.hasTextColumn, s.wrapLines, let (unit, value) = s.markdownWidth else { return nil }
        if unit == .percent { return .fraction(CGFloat(value) / 100) }
        invisiblesFlag.configure(for: Self.font(s, monospaced: document.showsMonospaced))
        return .points(TextColumn.width(of: value, in: Self.font(s, monospaced: document.showsMonospaced)) + (s.showInvisibles ? invisiblesFlag.labelWidth : 0))
    }

    /// A plugin has begun or stopped showing formatted text: the font and the column change in one layout.
    func textColumnChanged() {
        let hasColumn = latestSettings.limitMarkdownWidth && latestSettings.wrapLines
        guard hasColumn || typographyMonospaced != document.showsMonospaced else { return }
        // During an edit TextKit must not hear of another one.
        guard textView.textStorage?.editedMask.isEmpty ?? true, !textView.isLayingOut else {
            DispatchQueue.main.async { [weak self] in self?.textColumnChanged() }
            return
        }
        apply(settings: latestSettings)
    }

    /// Room at the end of a row for the label of its line break.
    var lineBreakLabelWidth: CGFloat { invisiblesFlag.on ? invisiblesFlag.labelWidth : 0 }

    /// A tab in no window only remembers the settings; `willShow` applies the last ones when it is shown.
    func apply(settings s: AppSettings, initial: Bool = false) {
        if !initial, wasInWindow, scrollView.window == nil {
            pendingSettings = s
            // Cheap, and edits of a background tab use it.
            indent = document.effectiveIndent(settings: s, text: textView.text)
            textView.options.indent = indent
            textView.options.tabWidth = s.tabWidth
            return
        }
        pendingSettings = nil
        // Other margins and the other font break the lines elsewhere, as another width of the window does: the same row stays.
        let isOtherWidth = !initial && s.wrapLines == settings.wrapLines
            && (s.textMargin != settings.textMargin || columnLimit(s) != textView.columnLimit || typographyMonospaced != document.showsMonospaced)
        let kept = isOtherWidth ? topToKeep() : nil, top = initial || isOtherWidth ? nil : topRow()
        let layoutChanged = applyNow(s, initial: initial)
        if layoutChanged {
            textView.topToPutBack = nil
            if let top { scrollRow(at: top.offset, by: top.dy) }
            if let kept { putBack(kept) }
        }
    }

    /// Called when the tab appears in a window, at its final size: applies what was put off while it was hidden.
    func willShow() {
        wasInWindow = true
        if let s = pendingSettings { apply(settings: s) } else { invalidateHighlights() }
        putHiddenTopBack()
    }

    private var wasInWindow = false

    /// Returns true when the rows of the text may have got other places.
    private func applyNow(_ s: AppSettings, initial: Bool) -> Bool {
        let old = settings
        settings = s
        indent = document.effectiveIndent(settings: s, text: textView.text)
        textView.options = EditorOptions(tabWidth: s.tabWidth, indent: indent, language: document.language,
                                         highlightCurrentLine: s.highlightCurrentLine, continueLists: s.continueLists,
                                         autoComplete: s.autoComplete, closeHTMLTags: s.closeHTMLTags,
                                         surroundSelection: s.surroundSelection)
        invisiblesFlag.on = s.showInvisibles
        // The text has its color in the storage; the backgrounds and the terminal do not touch it.
        let recolored = ColorTheme.allCases.contains { old.colors[$0].editorText != s.colors[$0].editorText }
        if old.colors != s.colors { applyColors(ofText: recolored) }
        // Each editor looks at its own old settings: the colors of the theme are changed by the first one.
        if !initial, ColorTheme.allCases.contains(where: { old.colors[$0].editorBackground != s.colors[$0].editorBackground }) { redrawBackgrounds() }
        let rowsMove = old.showInvisibles != s.showInvisibles || old.fontName != s.fontName || old.textFontName != s.textFontName
            || old.fontSize != s.fontSize || old.tabWidth != s.tabWidth || typographyMonospaced != document.showsMonospaced
        let limit = columnLimit(s), hadColumn = textView.columnLimit != nil, columnFlips = hadColumn != (limit != nil)
        invisiblesFlag.wraps = s.wrapLines
        textView.limitWidth(to: limit)
        if initial || recolored || rowsMove || columnFlips { applyTypography() }
        textView.numbersWidth = limit != nil && s.showLineNumbers ? ruler.ruleThickness : 0
        let previousMargin = textView.lineEndingMargin
        textView.lineEndingMargin = s.showInvisibles && !s.wrapLines ? invisiblesFlag.labelWidth : 0
        textView.textMargin = s.textMargin
        let marginMoved = textView.fitMargin()
        if initial || old.wrapLines != s.wrapLines { applyWrap(s.wrapLines) }
        if !s.wrapLines, previousMargin != textView.lineEndingMargin {
            if !initial, !old.showInvisibles, s.showInvisibles, let manager = textView.textLayoutManager,
               let viewport = manager.textViewportLayoutController.viewportRange {
                // Typography invalidates usage bounds. Restore the visible lines before
                // measuring, even when AppKit considers the existing frame large enough.
                manager.ensureLayout(for: viewport)
                textView.setFrameSize(textView.frame.size)
            } else {
                textView.sizeToFit()
            }
        }
        if initial || old.showLineNumbers != s.showLineNumbers || columnFlips {
            scrollView.hasVerticalRuler = s.showLineNumbers
            // Next to a column the text view draws them.
            scrollView.rulersVisible = s.showLineNumbers && limit == nil
            if !s.wrapLines {
                textView.fitMargin()
            } else if !initial {
                fitWrappedWidth()
            }
            textView.fitMargin()
        }
        updateLanguage()
        MainActor.assumeIsolated { jsonDiagnostics.configure() }
        if !initial, old.showInvisibles != s.showInvisibles { redrawFragments() }
        if !initial { invalidateHighlights() }
        textView.needsDisplay = true
        // New attributes for the whole text, colors too, turn the heights of the rows into estimates again.
        return recolored || rowsMove || marginMoved || columnFlips || old.wrapLines != s.wrapLines
    }

    /// The row at the top of the screen and how far it is scrolled above the edge; nil at the start of the text.
    func topRow() -> (offset: Int, dy: CGFloat)? {
        let y = scrollView.contentView.bounds.minY
        if y > 0, let top = topWhileHidden() { return (top.offset, top.dy) }
        guard y > 0, let row = textView.rows(in: scrollView.contentView.bounds).first else { return nil }
        return (row.range.location, y - row.minY)
    }

    /// Puts the row that shows the character at `offset` to the top of the screen, `dy` of it above the edge.
    func scrollRow(at offset: Int, by dy: CGFloat) {
        scrollRow(at: offset) { $0.minY + min(dy, $0.height - 1) }
    }

    /// Scrolls to the place `y` returns for the row with the character at `offset`. Heights above it are estimates
    /// until TextKit has laid the text out there: scrolling lays it out and may move the row, so repeat until it stays.
    func scrollRow(at offset: Int, to wanted: (NSRect) -> CGFloat) {
        let clip = scrollView.contentView
        for _ in 0..<8 {
            guard let line = ScreenLine.containing(offset, in: textView) else { return }
            let bottom = max(textView.frame.height, line.rect.maxY + textView.textContainerInset.height)
            if bottom > textView.frame.height { textView.setFrameSize(NSSize(width: textView.frame.width, height: bottom)) }
            // AppKit scrolls past the end of the text by the inset it adds next to the rounded corners of a window.
            let y = max(0, min(wanted(line.rect), bottom + clip.contentInsets.bottom - clip.bounds.height))
            if abs(clip.bounds.minY - y) < 0.25 { break }
            scroll(toY: y) // x stays: long unwrapped lines keep their position
            textView.layoutViewport()
        }
    }

    /// Re-reads the indent of the tab (after a menu choice or a reload) and tells the text view.
    func refreshIndent() { apply(settings: latestSettings) }

    /// The user chose another language, or the file got another extension.
    func languageChanged() { apply(settings: latestSettings) }

    /// The tab switched between the two fonts.
    func fontChoiceChanged() { apply(settings: latestSettings) }

    private var latestSettings: AppSettings { pendingSettings ?? settings }

    func setFontSize(_ size: CGFloat) {
        var s = latestSettings
        s.fontSize = Double(size)
        apply(settings: s)
    }

    /// Text color of the current settings; follows the light/dark appearance by itself.
    private var textColor = NSColor.textColor

    /// The text itself is recolored by `applyTypography`.
    private func applyColors(ofText: Bool = true) {
        let background = Theme.editorBackground(settings.colors)
        Theme.setBackgrounds(settings.colors)
        if ofText {
            textColor = Theme.editorText(settings.colors)
            textView.textColor = textColor // sets it in the whole storage
        }
        textView.backgroundColor = background
        scrollView.backgroundColor = background
        ruler.background = background
        decorations.backgroundChanged()
        applySelectionColor()
    }

    /// Also when the user picks another highlight color in System Settings.
    @objc private func applySelectionColor() { textView.selectionColor = Theme.selection(settings.colors) }

    private func applyTypography() {
        // NSTextView keeps the attributes a composition (input method, dead key) began with and brings them back when
        // it ends: everything typed after that would have the old size. So the composition ends first.
        textView.finishComposition()
        let isSwitched = typographyMonospaced != document.showsMonospaced
        typographyMonospaced = document.showsMonospaced
        let font = Self.font(settings, monospaced: typographyMonospaced)
        let para = NSMutableParagraphStyle()
        let space = (" " as NSString).size(withAttributes: [.font: font]).width
        invisiblesFlag.spaceWidth = space
        // The same room for every kind of break, so that the wrap position does not depend on it.
        if invisiblesFlag.on {
            invisiblesFlag.configure(for: font)
            para.tailIndent = -invisiblesFlag.labelWidth
        }
        para.tabStops = []
        para.defaultTabInterval = CGFloat(max(1, settings.tabWidth)) * space
        // Everything is in the column, see `TextColumn`.
        if textView.columnLimit != nil {
            textView.columnReserve = TextColumn.reserve(tab: para.defaultTabInterval)
            para.firstLineHeadIndent = textView.columnReserve
            para.headIndent = textView.columnReserve
            para.tailIndent -= textView.columnReserve
        }
        textView.font = font
        textView.defaultParagraphStyle = para
        textView.typingAttributes = [.font: font, .paragraphStyle: para, .foregroundColor: textColor]
        if let storage = textView.textStorage, storage.length > 0 {
            suppressChanges = true
            storage.beginEditing()
            storage.addAttributes([.font: font, .paragraphStyle: para, .foregroundColor: textColor], range: NSRange(location: 0, length: storage.length))
            storage.endEditing()
            suppressChanges = false
        }
        ruler.font = NSFont.monospacedDigitSystemFont(ofSize: max(9, font.pointSize - 2), weight: .regular)
        ruler.invalidateThickness()
        decorations.stylesChanged()
        textView.forgetWidth()
        if isSwitched { onFontSwitch?() }
    }

    private func applyWrap(_ wrap: Bool) {
        guard let container = textView.textContainer else { return }
        textView.forgetWidth()
        if wrap {
            scrollToLineStart()
            scrollView.hasHorizontalScroller = false
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width]
            container.widthTracksTextView = true
            textView.frame.size.width = textView.visibleWidth
            container.size = NSSize(width: textView.visibleWidth, height: .greatestFiniteMagnitude)
        } else {
            scrollView.hasHorizontalScroller = true
            container.widthTracksTextView = false
            container.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            textView.isHorizontallyResizable = true
            textView.autoresizingMask = []
            textView.frame.size.width = textView.visibleWidth
            scrollToLineStart()
        }
        relayout()
    }

    /// macOS 15 leaves the text as narrow as it was next to the line numbers when they go.
    func fitWrappedWidth() {
        if textView.numbersWidth > 0 { textView.numbersWidth = ruler.ruleThickness }
        scrollView.tile()
        let width = textView.visibleWidth
        // The column may have to move when only the numbers have another width.
        if textView.frame.width != width || textView.columnLimit != nil { textView.setFrameSize(NSSize(width: width, height: textView.frame.height)) }
    }

    /// The first characters of the lines, right of the line numbers. AppKit does not always put the text view at x = 0:
    /// in the editor shown at the first launch it starts under the numbers, at minus their width.
    func scrollToLineStart() {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: textView.frame.minX - clip.contentInsets.left, y: clip.bounds.minY))
        scrollView.reflectScrolledClipView(clip)
    }

    /// Fragments draw into cached layers; invalidating their layout makes the visible ones draw again.
    private func redrawFragments() {
        guard let tlm = textView.textLayoutManager else { return }
        if let r = visibleCharacterRange(margin: 0), let tr = textRange(r) { tlm.invalidateLayout(for: tr) }
        else { tlm.invalidateLayout(for: tlm.documentRange) }
        textView.layoutViewport()
        textView.updateViewportWidth()
        textView.needsDisplay = true
    }

    private func relayout() {
        guard let tlm = textView.textLayoutManager else { return }
        tlm.invalidateLayout(for: tlm.documentRange)
        textView.needsLayout = true
        textView.needsDisplay = true
    }

    /// The highlighter knows states along the whole text, so it is replaced only together with the language.
    private func updateLanguage() {
        if decorations.setCodeColors(on: settings.syntaxHighlighting), decorations.hasCode { colorsChanged() }
        let language = settings.syntaxHighlighting ? document.language : nil
        guard language?.id != highlighter?.language.id else { return }
        highlighter = language.map(SyntaxHighlighter.init)
        uncolored = nil
        languageIsNew = true
        highlighter?.onFilled = { [weak self] in self?.colorsChanged() }
        highlighter?.source = { [weak textView] in textView?.text ?? "" }
    }

    /// Replaces the whole text without marking the document dirty (reload from disk).
    func replaceAllText(_ text: String) {
        // The top of the screen stays at the same place of the same line: offsets mean nothing in another text.
        let top = topRow().map { row -> (line: Int, column: Int, dy: CGFloat) in
            let line = lineIndex.line(at: row.offset)
            return (line, row.offset - lineIndex.start(ofLine: line), row.dy)
        }
        suppressChanges = true
        textView.finishComposition()
        textView.collapseMultiSelection()
        textView.string = text
        document.undoManager.removeAllActions()
        suppressChanges = false
        decorations.flush()
        textView.topToPutBack = nil
        guard let top else { return }
        scrollRow(at: location(line: top.line, column: top.column), by: top.dy)
        // A hidden tab gets no layout of its own, and the next change needs the rows of this text.
        if scrollView.window == nil {
            textView.layoutViewport()
            if hiddenTop != nil { willHide() }
        }
    }

    func location(line: Int, column: Int) -> Int {
        let line = lineIndex.contentRange(ofLine: min(line, lineIndex.lineCount - 1))
        return line.location + min(column, line.length)
    }

    /// Turns every line break of the text into `ending`, which also becomes the kind for new lines. The new text is made
    /// in the background and can be cancelled; it is applied as one edit or not at all. `done` is called after a success.
    @discardableResult
    @MainActor
    func convertLineEndings(to ending: LineEnding, runner: TextCommandRunner? = nil, done: @escaping () -> Void = {}) -> Task<Void, Never>? {
        guard textView.isEditable else { return nil }
        guard let range = lineIndex.rangeOfBreaks(otherThan: ending) else {
            // The last command wins: one still at work would turn the breaks into its own kind afterwards.
            (runner ?? .shared(for: document)).cancel()
            document.chooseLineEnding(ending)
            done()
            return nil
        }
        return (runner ?? .shared(for: document)).run(
            work: { snapshot in
                let old = (snapshot as NSString).substring(with: range)
                guard let new = TextCodec.convertLineEndings(old, to: ending, isCancelled: { Task.isCancelled }) else { throw CancellationError() }
                return TextEdit(range, new)
            },
            failure: { $0.localizedDescription },
            completion: { [weak self] view, edit in
                guard let self else { return }
                let selection = view.selectedRange(), lines = self.lineIndex
                let start = lines.location(selection.location, afterConvertingTo: ending)
                let end = lines.location(NSMaxRange(selection), afterConvertingTo: ending)
                let top = self.topRow().map { (offset: lines.location($0.offset, afterConvertingTo: ending), dy: $0.dy) }
                self.document.chooseLineEnding(ending)
                view.collapseMultiSelection()
                view.apply([edit], selection: [NSRange(location: start, length: end - start)],
                           actionName: L("Переводы строк", "Line Endings", context: "undo"), scrolls: false, literal: true)
                if let top { self.scrollRow(at: top.offset, by: top.dy) }
                done()
            })
    }

    /// The position restored from the session, until the user scrolls (see `EditorController+Restore`).
    var restored: RestoredScroll?
    var restores = 0
    var lineNumberWidthScheduled = false
    /// The place of the tab while it is not on the screen.
    var hiddenTop: HiddenTop?

    func scroll(toY y: CGFloat) {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: Text changes

    @objc private func storageEdited(_ n: Notification) {
        guard let storage = n.object as? ZSoftTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
        let r = storage.editedCharacterRange
        textView.keptTop?.layoutsToCheck = 0 // its offset may be another character now
        if !suppressChanges { textView.textWasEdited(r) }
        lineIndex.update(textView.text, editedRange: r, changeInLength: storage.changeInLength)
        highlighter?.edited(in: textView.text, range: r, changeInLength: storage.changeInLength)
        uncolored?.edited(in: textView.text, range: r, changeInLength: storage.changeInLength)
        matchList.textEdited(r, changeInLength: storage.changeInLength)
        textView.moveDrawnRows(byEdit: r, changeInLength: storage.changeInLength)
        func moved(_ range: NSRange) -> NSRange { range.shifted(byEdit: r, changeInLength: storage.changeInLength) }
        coloredRange = coloredRange.map(moved)
        for i in shownColors.indices { shownColors[i].range = moved(shownColors[i].range) }
        attributedParts = attributedParts.map(moved)
        shownBrackets = shownBrackets.map(moved)
        hiddenTop?.move(byEdits: textView.editsBeingApplied ?? [TextEdit(NSRange(location: r.location, length: r.length - storage.changeInLength),
                                                                         textView.text.substring(with: r))])
        uncheckedRange = uncheckedRange.map { NSUnionRange(moved($0), r) } ?? r
        colorsMayDiffer = true
        matchedRange = nil
        // The document counts the edit in `onTextEdited`; the first text of the editor is not an edit.
        decorations.textEdited(r, changeInLength: storage.changeInLength, revision: document.revision + (onTextEdited == nil ? 0 : 1))
        if let onTextEdited {
            let old = NSRange(location: r.location, length: max(0, r.length - storage.changeInLength))
            onTextEdited(old, textView.text.substring(with: r))
        }
        MainActor.assumeIsolated { jsonDiagnostics.textChanged() }
        ruler.needsDisplay = true
        if ruler.digitsChanged { scheduleLineNumberWidth() }
        textView.contentWidthChanged()
        if document.undoManager.isUndoing || document.undoManager.isRedoing { unreportedHistoryChange = true }
    }

    /// With TextKit 2, NSTextView changes the text on undo and redo but does not call `didChangeText`. Without it the
    /// tab is not marked as changed and the session keeps the text from before the undo.
    @objc private func historyChanged() {
        if unreportedHistoryChange { textView.didChangeText() }
        if let edited = decorations.historyEdit {
            decorations.historyEdit = nil
            textView.returnToCell(changed: edited)
        }
    }

    /// Undo and redo bring characters back together with the font, color and paragraph style they had when they
    /// were removed. Those may be out of date, so the restored range gets the current ones.
    func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters), editedRange.length > 0,
              document.undoManager.isUndoing || document.undoManager.isRedoing else { return }
        textStorage.addAttributes(textView.typingAttributes, range: editedRange)
    }

    // MARK: NSTextViewDelegate

    func undoManager(for view: NSTextView) -> UndoManager? { document.undoManager }

    func textDidChange(_ notification: Notification) {
        unreportedHistoryChange = false
        decorations.flush()
        colorsChanged()
        guard !suppressChanges else { return }
        document.textDidChange()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        decorations.selectionChanged()
        updateBracketHighlight()
        ruler.needsDisplay = true
        // The number of the line with the caret has another color.
        if textView.numbersWidth > 0 { textView.needsDisplay = true }
        onSelectionChange?()
    }

    private var unwrappedRoom: CGFloat = 0

    /// Without wrapping the text view keeps its width in a narrower window, but wide margins shrink. The rows stay.
    @objc private func visibleWidthChanged() {
        guard textView.isHorizontallyResizable else { return }
        textView.fitMargin()
        let room = styler.visibleWidth()
        guard room != unwrappedRoom else { return }
        unwrappedRoom = room
        decorations.roomChanged(from: nil)
    }

    @objc private func boundsChanged() {
        ruler.needsDisplay = true
        scheduleHighlighting()
        decorations.placeViews()
        onScroll?()
    }

    // MARK: Highlighting
    //
    // Syntax colors and the bracket pair are TextKit 2 rendering attributes (they do not touch the text storage or
    // undo). Only the visible part of the text (plus a margin) is processed, once per runloop turn after a scroll,
    // edit or selection change, so the cost does not depend on the file size.
    //
    // Drawing rendering attributes takes time proportional to the length of the paragraph for each of them. So the
    // colors of lines from `paragraphColors` characters on are a part of the paragraph given to TextKit
    // (`textContentStorage(_:textParagraphWith:)`), and layout fragments draw the matches themselves (`MatchList`). So are
    // the colors of lines with decorations of plugins: rendering attributes would win over the colors of the plugins.

    static let paragraphColors = 1_000

    /// Characters whose syntax color was set or removed since the launch, in all tabs. Tests check that an action touches
    /// only the colors that change.
    nonisolated(unsafe) static var recolored = 0

    private var highlightScheduled = false
    /// The syntax colors here are `shownColors`; nothing is done while the screen stays inside and `colorsMayDiffer` is off.
    private var coloredRange: NSRange?
    private var shownColors: [ColorRun] = []
    /// The text, its language or what the highlighter knows has changed: the colors on the screen are compared again.
    private var colorsMayDiffer = false
    /// Here TextKit may have other colors than `shownColors`: characters get the attributes of their neighbors when they
    /// are typed. It is asked only about this part, as reading the attributes back is slow.
    private var uncheckedRange: NSRange?
    /// `matchList` has the matches of this part of the text; nil when they have to be found again.
    private var matchedRange: NSRange?
    /// Where our rendering attributes may be: also outside `coloredRange`, where they may be outdated. They are compared
    /// again when that place gets on the screen.
    private var attributedParts: [NSRange] = []
    /// Attributes of the places passed while scrolling are removed at once when there are more characters than this.
    private static let mostAttributed = 100_000
    /// The colors of another language, or of none, are everywhere in `attributedParts`.
    private var languageIsNew = false
    /// Characters that have the background of the bracket pair.
    private var shownBrackets: [NSRange] = []

    /// Compares everything around the screen again, with what TextKit really has.
    func invalidateHighlights() {
        uncheckedRange = NSRange(location: 0, length: textView.text.length)
        matchedRange = nil
        colorsChanged()
    }

    func colorsChanged() {
        colorsMayDiffer = true
        scheduleHighlighting()
    }

    /// The colors of the syntax move between the attributes of TextKit and the paragraphs, see `updateRenderingColors`.
    func decorationsChanged() { if highlighter != nil { colorsChanged() } }

    /// After a scroll or a move of the caret, which change no colors by themselves.
    private func scheduleHighlighting() {
        guard !highlightScheduled else { return }
        highlightScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.highlightScheduled = false
            self?.highlightVisibleText()
        }
    }

    /// Paragraphs currently on screen, extended by a margin.
    func visibleCharacterRange(margin: Int = 3000) -> NSRange? {
        let rows = textView.visibleRows()
        guard let first = rows.first, let last = rows.last else { return nil }
        let a = max(0, first.paragraph.location - margin), b = min(textView.text.length, NSMaxRange(last.paragraph) + margin)
        return b >= a ? NSRange(location: a, length: b - a) : nil
    }

    private func textRange(_ r: NSRange) -> NSTextRange? {
        guard let tcm = textView.textLayoutManager?.textContentManager,
              let s = tcm.location(tcm.documentRange.location, offsetBy: r.location),
              let e = tcm.location(s, offsetBy: r.length) else { return nil }
        return NSTextRange(location: s, end: e)
    }

    private func highlightVisibleText() {
        guard scrollView.window != nil || !wasInWindow else { return }
        // The view lays out the place it was scrolled to first. When we lay text out there before it, macOS 15 sometimes
        // makes the view as low as the window for a moment, and the scroll position jumps to the top.
        textView.layoutSubtreeIfNeeded()
        guard let screen = visibleCharacterRange(margin: 0), let around = visibleCharacterRange(), around.length > 0 else { return }
        let unchecked = uncheckedRange
        updateSyntaxColors(screen: screen, around: around)
        if matchedRange?.contains(screen) != true {
            let old = matchList.ranges
            matchList.ranges = searchHighlight?.matches(in: textView.text, range: around, limit: 5000).filter { $0.length > 0 } ?? []
            matchedRange = around
            if !old.isEmpty || !matchList.ranges.isEmpty { redrawMatches(in: around) }
        }
        updateBracketAttributes(in: around, unchecked: unchecked)
    }

    private func updateSyntaxColors(screen: NSRange, around: NSRange) {
        if !colorsMayDiffer, let known = coloredRange, known.contains(screen) { return }
        let known = coloredRange.flatMap { $0.touches(around) ? $0 : nil }
        let added = known.map { around.parts(outside: $0) } ?? [around]
        if !colorsMayDiffer, let known {
            // Scrolled on: only the part that was not there.
            for part in added {
                let new = updateRenderingColors(in: part, unchecked: [part])
                shownColors.insert(contentsOf: new, at: part.location < known.location ? 0 : shownColors.count)
            }
            coloredRange = NSUnionRange(known, around)
            added.forEach(updateParagraphColors)
        } else {
            // One character more on both sides of an edit: TextKit may have joined its attributes with the neighbors'.
            let edited = uncheckedRange.map { NSIntersectionRange(NSRange(location: max(0, $0.location - 1), length: $0.length + 2), around) }
            shownColors = updateRenderingColors(in: around, unchecked: added + (edited.map { $0.length > 0 ? [$0] : [] } ?? []))
            coloredRange = around
            updateParagraphColors(in: around)
        }
        colorsMayDiffer = false
        uncheckedRange = nil
        guard languageIsNew || attributedParts.reduce(0, { $0 + $1.length }) > Self.mostAttributed else { return }
        languageIsNew = false
        for part in attributedParts { part.parts(outside: around).forEach(removeColors) }
        attributedParts = highlighter == nil ? [] : [around]
        shownColors = ColorRun.clipped(shownColors, to: around)
        coloredRange = around
    }

    /// Changes the colors in `r` only where they differ from the ones there: for every change the paragraph is drawn again.
    /// Returns the new ones. The ones there are `shownColors`, and in the `unchecked` parts what TextKit has.
    private func updateRenderingColors(in r: NSRange, unchecked: [NSRange]) -> [ColorRun] {
        guard let tlm = textView.textLayoutManager else { return [] }
        var shown = ColorRun.clipped(shownColors, to: r)
        for part in unchecked where part.length > 0 {
            shown = shown.flatMap { run in run.range.parts(outside: part).map { ColorRun(range: $0, color: run.color) } }
            guard attributedParts.contains(where: { NSIntersectionRange($0, part).length > 0 }) else { continue }
            let at = shown.firstIndex { $0.range.location >= part.location } ?? shown.count
            shown.insert(contentsOf: renderingColors(.foregroundColor, in: part), at: at)
        }
        var wanted: [ColorRun] = []
        if let highlighter {
            let decorated = decorations.decoratedLines(in: r)
            for part in lineIndex.ranges(in: r, withoutLinesLongerThan: Self.paragraphColors) {
                for part in decorated.reduce([part], { parts, line in parts.flatMap { $0.parts(outside: line) } }) {
                    for t in highlighter.tokens(in: textView.text, range: part) { wanted.append(ColorRun(range: t.range, color: Theme.color(for: t.kind))) }
                }
            }
        }
        let changes = ColorRun.changes(from: shown, to: wanted)
        for change in changes {
            guard let range = textRange(change.range) else { continue }
            Self.recolored += change.range.length
            if let color = change.color { tlm.addRenderingAttribute(.foregroundColor, value: color, for: range) }
            else { tlm.removeRenderingAttribute(.foregroundColor, for: range) }
        }
        if !wanted.isEmpty { noteAttributes(in: r) }
        redrawParagraphs(with: changes.map(\.range))
        return wanted
    }

    private func noteAttributes(in r: NSRange) {
        if let i = attributedParts.firstIndex(where: { $0.touches(r) }) { attributedParts[i] = NSUnionRange(attributedParts[i], r) }
        else { attributedParts.append(r) }
    }

    private func removeColors(in r: NSRange) {
        guard let range = textRange(r), !range.isEmpty else { return }
        textView.textLayoutManager?.removeRenderingAttribute(.foregroundColor, for: range)
    }

    /// The colors TextKit has in `r` now.
    private func renderingColors(_ key: NSAttributedString.Key, in r: NSRange) -> [ColorRun] {
        guard let tlm = textView.textLayoutManager, let start = textRange(NSRange(location: r.location, length: 0))?.location else { return [] }
        var runs: [ColorRun] = []
        tlm.enumerateRenderingAttributes(from: start, reverse: false) { _, attributes, range in
            let a = r.location + tlm.offset(from: start, to: range.location)
            guard a < NSMaxRange(r) else { return false }
            guard let color = attributes[key] as? NSColor else { return true }
            let run = NSIntersectionRange(NSRange(location: a, length: tlm.offset(from: range.location, to: range.endLocation)), r)
            if run.length > 0 { runs.append(ColorRun(range: run, color: color)) }
            return true
        }
        return runs
    }

    private func updateBracketAttributes(in r: NSRange, unchecked: NSRange?) {
        guard let tlm = textView.textLayoutManager else { return }
        let wanted = (bracketPair.map { [$0.0, $0.1] } ?? []).map { NSRange(location: $0, length: 1) }.filter { r.contains($0) }
        guard unchecked != nil || wanted != shownBrackets else { return }
        // An edit may leave the background on the characters next to the bracket.
        var shown = shownBrackets
        if let unchecked, !shown.isEmpty {
            let edited = NSIntersectionRange(NSRange(location: max(0, unchecked.location - 1), length: unchecked.length + 2), r)
            if edited.length > 0 { shown += renderingColors(.backgroundColor, in: edited).map(\.range) }
        }
        let removed = shown.filter { !wanted.contains($0) }, added = wanted.filter { !shown.contains($0) }
        for old in removed {
            if let tr = textRange(old), !tr.isEmpty { tlm.removeRenderingAttribute(.backgroundColor, for: tr) }
        }
        for new in wanted where unchecked != nil || !shownBrackets.contains(new) {
            if let tr = textRange(new) { tlm.addRenderingAttribute(.backgroundColor, value: Theme.bracket, for: tr) }
        }
        shownBrackets = wanted
        redrawParagraphs(with: (removed + added).sorted { $0.location < $1.location })
    }

    /// An edit above (an opened comment) can change the colors of a line TextKit already has: it asks for the paragraph again.
    private func updateParagraphColors(in r: NSRange) {
        guard let tlm = textView.textLayoutManager, let storage = textView.textStorage else { return }
        let code = decorations.placedCode(in: r)
        let decorated = highlighter == nil ? decorations.lines(of: code) : decorations.decoratedLines(in: r)
        for l in lineIndex.line(at: r.location)...lineIndex.line(at: NSMaxRange(r)) {
            let line = lineIndex.contentRange(ofLine: l)
            guard line.length > Self.paragraphColors || line.length > 0 && decorated.contains(where: { $0.contains(line) }), line.length <= SyntaxHighlighter.longestLine,
                  !textView.isInPieces(line), let at = textRange(NSRange(location: line.location, length: 0))?.location,
                  let paragraph = tlm.textLayoutFragment(for: at)?.textElement as? NSTextParagraph else { continue }
            let shown = (paragraph as? ColoredParagraph)?.tokens ?? []
            guard shown != paragraphTokens(line, code.filter { NSIntersectionRange($0.decoration.range, line).length > 0 }).all,
                  // A view may stand in place of the code.
                  code.isEmpty || shown != paragraphTokens(line, decorations.placed(in: line)).all else { continue }
            storage.beginEditing()
            storage.edited(.editedAttributes, range: line, changeInLength: 0)
            storage.endEditing()
        }
    }

    /// Colors of the syntax in a line, relative to its start.
    private struct LineTokens {
        /// Of the language of the tab.
        var own: [Token]
        /// Of every decoration with code.
        var code: [[Token]]
        var all: [Token] { code.isEmpty ? own : own + code.joined() }
    }

    /// `placed`: decorations of the line. The language of the tab has no say inside of code.
    private func paragraphTokens(_ line: NSRange, _ placed: [DecorationStore.Placed]) -> LineTokens {
        var own = highlighter?.tokens(in: textView.text, range: line) ?? []
        if !own.isEmpty { own = Token.cut(own, outside: placed.compactMap(\.decoration.syntax?.code).filter { $0.length > 0 }.sorted { $0.location < $1.location }) }
        for i in own.indices { own[i].range.location -= line.location }
        return LineTokens(own: own, code: decorations.codeTokens(placed, in: line))
    }

    /// Fragments that show other matches than the current ones draw again.
    private func redrawMatches(in r: NSRange) {
        guard let tlm = textView.textLayoutManager, let start = textRange(NSRange(location: r.location, length: 0))?.location else { return }
        var outdated: [InvisiblesLayoutFragment] = []
        tlm.enumerateTextLayoutFragments(from: start, options: []) { fragment in
            guard let f = fragment as? InvisiblesLayoutFragment, let range = f.characterRange, range.location < NSMaxRange(r) else { return false }
            if let shown = f.shownMatches, shown != matchList.inside(range) { outdated.append(f) }
            return true
        }
        redraw(outdated)
    }

    /// Paragraphs drawn before their rendering attributes changed show the old ones until they are drawn again. `changed` is
    /// in the order of the text. Those not drawn yet, as most of the margin around the screen, need nothing.
    private func redrawParagraphs(with changed: [NSRange]) {
        guard let first = changed.first, let last = changed.last, let top = textView.drawnRows.first, let bottom = textView.drawnRows.last,
              let tlm = textView.textLayoutManager else { return }
        let from = max(first.location, top.paragraph.location), to = min(NSMaxRange(last), NSMaxRange(bottom.paragraph))
        guard from < to, let start = textRange(NSRange(location: from, length: 0))?.location else { return }
        var outdated: [InvisiblesLayoutFragment] = [], i = 0
        tlm.enumerateTextLayoutFragments(from: start, options: []) { fragment in
            guard let f = fragment as? InvisiblesLayoutFragment, let range = f.characterRange, range.location < to else { return false }
            while i < changed.count, NSMaxRange(changed[i]) <= range.location { i += 1 }
            if i < changed.count, changed[i].location < NSMaxRange(range), f.shownMatches != nil { outdated.append(f) }
            return true
        }
        redraw(outdated)
    }

    /// Code, highlights and blocks have other colors on another background.
    private func redrawBackgrounds() {
        // Only paragraphs in the viewport have views with a drawing.
        guard let tlm = textView.textLayoutManager, let shown = tlm.textViewportLayoutController.viewportRange else { return }
        var outdated: [InvisiblesLayoutFragment] = []
        tlm.enumerateTextLayoutFragments(from: shown.location, options: []) { fragment in
            guard fragment.rangeInElement.location.compare(shown.endLocation) == .orderedAscending else { return false }
            if let f = fragment as? InvisiblesLayoutFragment, f.hasBackgrounds { outdated.append(f) }
            return true
        }
        redraw(outdated)
    }

    private func redraw(_ outdated: [InvisiblesLayoutFragment]) {
        guard !outdated.isEmpty, let tlm = textView.textLayoutManager else { return }
        // Every fragment is drawn into a view of its own, and nothing in TextKit asks for drawing without a new layout.
        // A new layout is the way out if a later macOS has no such views; for long lines it is slow.
        let views = textView.subviews.flatMap { $0.subviews.isEmpty ? [$0] : $0.subviews }
            .map { (view: $0, frame: textView.convert($0.bounds, from: $0).insetBy(dx: -1, dy: -1), height: $0.frame.height) }
        let origin = textView.textContainerOrigin
        for f in outdated {
            let frame = f.layoutFragmentFrame.offsetBy(dx: origin.x, dy: origin.y)
            let center = NSPoint(x: frame.midX, y: frame.midY)
            let own = views.filter { $0.frame.contains(center) && $0.height < frame.height + 40 }
            if !own.isEmpty { own.forEach { $0.view.needsDisplay = true } }
            else if frame.intersects(textView.visibleRect) { tlm.invalidateLayout(for: f.rangeInElement) }
            // Scrolled away together with its view. It gets a new one, drawn anew, when it comes back; a new layout now
            // would be repeated on every key.
            else { f.forgetDrawing() }
        }
    }

    private func updateBracketHighlight() {
        let old = bracketPair
        bracketPair = nil
        let sel = textView.selectedRange()
        if settings.highlightBrackets, sel.length == 0, !textView.hasMultiSelection {
            bracketPair = BracketMatcher.match(in: textView.text, caret: sel.location)
        }
        if old.map({ [$0.0, $0.1] }) != bracketPair.map({ [$0.0, $0.1] }) { scheduleHighlighting() }
    }

    // MARK: NSTextLayoutManagerDelegate

    func textLayoutManager(_ textLayoutManager: NSTextLayoutManager, textLayoutFragmentFor location: NSTextLocation,
                           in textElement: NSTextElement) -> NSTextLayoutFragment {
        InvisiblesLayoutFragment.layouts += 1
        let f = InvisiblesLayoutFragment(textElement: textElement, range: textElement.elementRange)
        f.flag = invisiblesFlag
        f.matches = matchList
        return f
    }

    /// Also at the size of a tab with another font: styles only take the family from `mono`.
    var styler: DecorationStyler {
        DecorationStyler(mono: Self.font(settings), visibleWidth: { [weak textView] in
            guard let textView else { return 0 }
            return max(1, textView.visibleWidth - 2 * textView.textContainerInset.width - 2 * (textView.textContainer?.lineFragmentPadding ?? 0))
        }, tableSize: { [weak decorations] in decorations?.tableSize($0, room: $1) },
           column: { [weak textView] in textView?.column },
           blockWidth: { [weak decorations] in decorations?.width(ofBlock: $0) ?? 0 },
           labelWidth: lineBreakLabelWidth)
    }

    // MARK: Caret position

    /// 1-based line and column (UTF-16 units) of the caret, and the selection length.
    func caretPosition() -> (line: Int, column: Int, selected: Int) {
        let sel = textView.selectedRange()
        let loc = min(sel.location, textView.text.length)
        let line = lineIndex.line(at: loc)
        let selected = textView.block != nil ? textView.blockCharacterCount : sel.length
        return (line + 1, loc - lineIndex.start(ofLine: line) + 1, selected)
    }

    /// The caret is in a line that is too long for syntax colors or is in pieces, in a tab that has them.
    var caretLineHasNoColors: Bool {
        guard highlighter != nil else { return false }
        let line = lineIndex.contentRange(ofLine: lineIndex.line(at: textView.selectedRange().location))
        return line.length > SyntaxHighlighter.longestLine || line.length > Self.paragraphColors && textView.isInPieces(line)
    }

    /// Moves the caret to a 1-based line (and optional column) and scrolls there.
    func goTo(line: Int, column: Int = 1) {
        let l = min(max(1, line), lineIndex.lineCount) - 1
        let r = lineIndex.contentRange(ofLine: l)
        let loc = r.location + min(max(0, column - 1), r.length)
        textView.setSelectedRange(NSRange(location: loc, length: 0))
        textView.scrollRangeToVisible(NSRange(location: loc, length: 0))
        textView.window?.makeFirstResponder(textView)
    }
}

/// Paragraph with syntax colors, for lines too long for rendering attributes, and with decorations of plugins.
final class ColoredParagraph: NSTextParagraph {
    /// Relative to the start of the paragraph.
    let tokens: [Token]
    /// nil: no plugin decorates it.
    let look: ParagraphLook?

    init(_ text: NSAttributedString, tokens: [Token], look: ParagraphLook? = nil) {
        self.tokens = tokens
        self.look = look
        super.init(attributedString: text)
    }
}

extension EditorController: NSTextContentStorageDelegate {
    /// The one place where the look of a paragraph is put together: the colors of the syntax first, then the decorations of
    /// plugins, each with the colors of its code; the layout fragment adds the invisibles. `range` may be a piece of a line; those have neither.
    func textContentStorage(_ storage: NSTextContentStorage, textParagraphWith range: NSRange) -> NSTextParagraph? {
        let placed = decorations.placed(in: range)
        guard !placed.isEmpty || highlighter != nil && range.length > Self.paragraphColors && range.length <= SyntaxHighlighter.longestLine + 2,
              let text = storage.textStorage else { return nil }
        var line = range
        while line.length > 0, [0x0A, 0x0D].contains(textView.text.character(at: NSMaxRange(line) - 1)) { line.length -= 1 }
        guard !placed.isEmpty || line.length > Self.paragraphColors && line.length <= SyntaxHighlighter.longestLine
                && !textView.isInPieces(lineIndex.contentRange(ofLine: lineIndex.line(at: range.location))) else { return nil }
        let tokens = paragraphTokens(line, placed)
        guard !tokens.own.isEmpty || !placed.isEmpty else { return nil }
        let colored = NSMutableAttributedString(attributedString: text.attributedSubstring(from: range))
        colored.beginEditing()
        for t in tokens.own { colored.addAttribute(.foregroundColor, value: Theme.color(for: t.kind), range: t.range) }
        let look = placed.isEmpty ? nil : styler.apply(placed, to: colored, at: range, content: line, isLast: NSMaxRange(range) == textView.text.length, code: tokens.code)
        colored.endEditing()
        return ColoredParagraph(colored, tokens: tokens.all, look: look)
    }
}

/// Colors of the editor; dynamic system colors follow the light/dark appearance.
enum Theme {
    static func color(for kind: TokenKind) -> NSColor {
        switch kind {
        case .keyword: return keyword
        case .string: return string
        case .comment: return comment
        case .number: return number
        case .tag: return tag
        case .attribute: return attribute
        }
    }

    // Dark variants are lighter than the system colors, which are too dim on the gray-blue background (3.4:1).
    private static let keyword = dynamic(light: .systemPink, dark: color(0xFF8FB5))
    private static let string = dynamic(light: .systemRed, dark: color(0xFF9A85))
    private static let comment = dynamic(light: .systemGray, dark: color(0xB4BED0))
    private static let number = dynamic(light: .systemBlue, dark: color(0x8EC2FF))
    private static let tag = dynamic(light: color(0x00727A), dark: color(0x6FD6C9))
    private static let attribute = dynamic(light: color(0x8A5A00), dark: color(0xE5C07B))
    static let searchMatch = dynamic(light: .systemYellow.withAlphaComponent(0.35), dark: .systemYellow.withAlphaComponent(0.25))
    static let bracket = NSColor.systemTeal.withAlphaComponent(0.35)
    static let invisible = dynamic(light: color(0x9A00E6), dark: color(0xD58CFF))
    static let suspiciousInvisible = NSColor.systemOrange

    static func editorBackground(_ c: ColorSettings) -> NSColor {
        dynamic(light: color(c.light.editorBackground), dark: color(c.dark.editorBackground))
    }

    static func editorText(_ c: ColorSettings) -> NSColor {
        dynamic(light: color(c.light.editorText), dark: color(c.dark.editorText))
    }

    /// Contrast of the selection with the dark background: the colors of the highlighting still read on it.
    static let selectionContrast = 1.45

    /// Background of the selected text in the active window. The system color is too bright for the colored text of the dark
    /// theme (comments had 2.5:1), so there it is softened; the hue chosen in macOS stays.
    static func selection(_ c: ColorSettings) -> NSColor {
        dynamic(light: .selectedTextBackgroundColor, dark: NSColor(name: nil) { appearance in
            softened(.selectedTextBackgroundColor, on: c.dark.editorBackground, appearance)
        })
    }

    /// The system selection color may be translucent: with the graphite highlight it is white at 25%.
    static func softened(_ system: NSColor, on background: HexColor, _ appearance: NSAppearance) -> NSColor {
        var result = system
        appearance.performAsCurrentDrawingAppearance {
            guard let s = system.usingColorSpace(.sRGB) else { return }
            func byte(_ v: CGFloat) -> UInt32 { UInt32((min(max(v, 0), 1) * 255).rounded()) }
            let opaque = HexColor(rgb: byte(s.redComponent) << 16 | byte(s.greenComponent) << 8 | byte(s.blueComponent))
            result = color(opaque.softened(opacity: Double(s.alphaComponent), on: background, contrast: selectionContrast))
        }
        return result
    }

    private static func color(_ rgb: UInt32) -> NSColor { color(HexColor(rgb: rgb)) }

    static func color(_ c: HexColor) -> NSColor {
        NSColor(srgbRed: CGFloat(c.red) / 255, green: CGFloat(c.green) / 255, blue: CGFloat(c.blue) / 255, alpha: 1)
    }

    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
    }

    static func apply(_ theme: AppSettings.Theme) {
        switch theme {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}
