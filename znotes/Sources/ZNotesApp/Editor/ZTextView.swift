import AppKit
import CSoftText
import ZNotesCore

/// Editing options the text view needs; kept in sync with `AppSettings` by the editor controller.
struct EditorOptions {
    var tabWidth = 4
    var indent: IndentStyle = .spaces(4)
    /// Known language of the file (Enter after an opening bracket indents).
    var language: SyntaxLanguage?
    var highlightCurrentLine = true
    /// Enter in a list starts the next item (`continueLists` of the settings).
    var continueLists = true
    /// The list of words opens by itself (`autoComplete` of the settings).
    var autoComplete = true
    /// `>` of an HTML tag adds the closing one (`closeHTMLTags` of the settings).
    var closeHTMLTags = true
    /// A bracket or a quote typed over a selection goes around it (`surroundSelection` of the settings).
    var surroundSelection = true
}

/// Pasteboard marker: the string on the pasteboard was copied from a block selection.
extension NSPasteboard.PasteboardType {
    static let znotesBlock = NSPasteboard.PasteboardType("org.znotes.block-selection")
    /// The string was copied or dragged from an editor of znotes: its line breaks stay as they are when it comes back.
    static let znotesText = NSPasteboard.PasteboardType("org.znotes.text")
}

/// Plain-text NSTextView on TextKit 2 with block (column) selection, multiple carets, line commands and
/// one-step-undo batch edits. Everything else (typing, IME, plain selection) is stock NSTextView.
final class ZTextView: PlainTextView {
    /// Files dropped onto the editor open as tabs instead of being inserted as text.
    var onDropFiles: (([URL]) -> Void)?
    /// Background of the selected text in the active window: of the plain selection, the block, the extra selections, and
    /// tables with their cells.
    var selectionColor = NSColor.selectedTextBackgroundColor {
        didSet {
            selectedTextAttributes[.backgroundColor] = selectionColor
            needsDisplay = true
            decorations?.selectionColorChanged()
        }
    }
    /// Of the block and the extra selections as they are drawn now.
    private var multiSelectionColor: NSColor { window?.isKeyWindow == true ? selectionColor : .unemphasizedSelectedTextBackgroundColor }
    /// Called when the block selection or the extra carets change (status bar, redraw).
    var onMultiSelectionChange: (() -> Void)?

    /// Decorations of plugins, owned by the editor.
    weak var decorations: EditorDecorations?
    /// The last selection put over hidden text, with its fixed end.
    private var jumpedSelection: (range: NSRange, anchor: Int)?

    var lineIndex = LineIndex()
    /// The break of every new line made here (`Document.lineEnding`).
    var lineEnding: LineEnding = .lf
    /// Clipboard used by copy/cut/paste (tests use a private pasteboard).
    var pasteboard = NSPasteboard.general
    var options = EditorOptions() { didSet { needsDisplay = true } }
    /// Where the text stops being JSON: the character there is underlined. Set by `JSONDiagnostics`.
    var errorMark: Int? { didSet { if oldValue != errorMark { needsDisplay = true } } }
    /// The fields of the snippet being filled in.
    var snippet: SnippetSession?
    /// Modifiers of the key being handled: ⇧Enter comes as the same command as Enter. Tests put their own here, as
    /// `currentEvent` is only set by the event loop.
    var keyModifiers: () -> NSEvent.ModifierFlags = {
        guard let event = NSApp.currentEvent, event.type == .keyDown else { return [] }
        return event.modifierFlags
    }

    /// Extra scrollable space after the longest line when wrapping is off.
    var lineEndingMargin: CGFloat = 0

    var viewportWidth: CGFloat = 0

    /// Width of the text area on screen. The clip view reaches under the line numbers, which cover its left inset.
    var visibleWidth: CGFloat {
        guard let clip = enclosingScrollView?.contentView else { return frame.width }
        return clip.bounds.width - clip.contentInsets.left - clip.contentInsets.right
    }

    /// The setting: points between the text and the edges, left and right. A narrow window has less, see `fitMargin`.
    var textMargin = AppSettings.defaultTextMargin
    /// What it is now: the inset of the container and the padding of its lines together.
    private var margin: CGFloat { textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0) }
    private var isFittingMargin = false

    private var fittingMargin: CGFloat { AppSettings.effectiveTextMargin(textMargin, width: visibleWidth) }

    /// Set by the editor: the text is a column of this width in the middle (`limitMarkdownWidth`). Only with wrapping.
    private(set) var columnLimit: TextColumn.Limit?
    /// Where the column is now. `textContainerInset` has the margins around everything, also here: plugins read them.
    private(set) var column: TextColumn?
    var columnReserve = TextColumn.widest
    /// The line numbers in the text view, left of the column. Their own view is hidden then: next to the edge of a wide window
    /// they would be far from the text. 0: there are none.
    var numbersWidth: CGFloat = 0

    private func fittingColumn(_ limit: TextColumn.Limit) -> TextColumn {
        TextColumn(limit, area: visibleWidth, numbers: numbersWidth, textMargin: textMargin, reserve: columnReserve)
    }

    /// `fitMargin` puts the text there. nil: the text takes the whole width again.
    func limitWidth(to limit: TextColumn.Limit?) {
        columnLimit = limit
        guard limit == nil, column != nil, let container = textContainer else { return }
        isFittingMargin = true
        defer { isFittingMargin = false }
        column = nil
        numbersWidth = 0
        container.lineFragmentPadding = 0
        textContainerInset.width = 0
        container.widthTracksTextView = true
        container.size.width = frame.width
        invalidateTextContainerOrigin()
    }

    private func fitColumn(_ limit: TextColumn.Limit) -> Bool {
        let new = fittingColumn(limit)
        guard !isFittingMargin, let container = textContainer,
              new != column || container.widthTracksTextView || container.size.width != new.containerWidth else { return false }
        isFittingMargin = true
        defer { isFittingMargin = false }
        let old = column
        column = new
        container.widthTracksTextView = false
        if container.lineFragmentPadding != 0 { container.lineFragmentPadding = 0 }
        if container.size.width != new.containerWidth { container.size = NSSize(width: new.containerWidth, height: .greatestFiniteMagnitude) }
        textContainerInset.width = new.margin + numbersWidth / 2
        invalidateTextContainerOrigin()
        needsLayout = true
        needsDisplay = true
        decorations?.roomChanged(from: old)
        return true
    }

    /// Gives the text the margins for its width on the screen. True: they are other ones now.
    @discardableResult
    func fitMargin() -> Bool {
        if let columnLimit, !isHorizontallyResizable { return fitColumn(columnLimit) }
        let old = margin, new = fittingMargin
        guard !isFittingMargin, new != old, let container = textContainer else { return false }
        isFittingMargin = true // AppKit may set the size of the view in between
        defer { isFittingMargin = false }
        // The padding of TextKit: selections and backgrounds of whole rows are drawn over it.
        let padding = min(5, new)
        if container.lineFragmentPadding != padding { container.lineFragmentPadding = padding }
        textContainerInset.width = new - padding
        if isHorizontallyResizable {
            // The lines are as wide as before, only their place is another one.
            if usageIsStale { knownWidth += new - old }
            viewportWidth = 0
            widthMustRefit = true
            widthMayShrink = true
            // Scrolled to the right, the same letters stay at the edge. When the start of the lines is seen, so is the margin.
            if let scrollView = enclosingScrollView {
                let clip = scrollView.contentView, start = frame.minX - clip.contentInsets.left
                if clip.bounds.minX > start {
                    let x = clip.bounds.minX - start <= old ? start : max(start, clip.bounds.minX + new - old)
                    clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
                    scrollView.reflectScrolledClipView(clip)
                }
            }
        }
        needsLayout = true
        needsDisplay = true
        return true
    }

    /// The text changed: an unwrapped view may now be wider than its longest line needs.
    func contentWidthChanged() {
        guard isHorizontallyResizable else { return }
        // A change that did not ask first (a reload) may have shortened any line.
        if !editWasExamined { widestMayShorten = true }
        editWasExamined = false
        widthMayShrink = true
        needsLayout = true
    }

    /// The whole text is laid out anew (font, wrapping): what TextKit knows about widths is true again.
    func forgetWidth() {
        viewportWidth = 0
        usageIsStale = false
        knownWidth = 0
        widthMustRefit = true
        widthMayShrink = isHorizontallyResizable
        widestMayShorten = false
        needsLayout = true
    }

    private var widthMayShrink = false
    /// The layout is new: the view takes the width of the text once, even a narrower one.
    private var widthMustRefit = false
    /// The pending edit touches a line as wide as the widest known one.
    private var widestMayShorten = false
    private var editWasExamined = false
    /// Paragraphs, or pieces of long lines, measured before edits (tests: a key must not walk the whole line).
    private(set) var paragraphsMeasured = 0
    /// TextKit's usage bounds keep the width of a line after it was shortened or deleted, and only a layout of the
    /// whole text would correct them. From then on the widest line is `knownWidth`: what has been on screen since.
    private var usageIsStale = false
    private var knownWidth: CGFloat = 0

    // Asked before the text changes: the only moment to see how wide the lines to be edited are.
    override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        if replacementStrings != nil, composingCalls == 0, !isInHistory { finishComposition() }
        if let replacementStrings, separatesBreaks(affectedRanges.map(\.rangeValue), replacementStrings) { return false }
        let allowed = super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings)
        if allowed, let replacementStrings {
            editWasAnnounced = true
            unannouncedEdit = nil
            if isDropping, let r = affectedRanges.first?.rangeValue, let s = replacementStrings.first, !s.isEmpty {
                droppedEnd = r.location + s.utf16.count
            }
            examine(affectedRanges.map(\.rangeValue))
            pendingChange = affectedRanges.count == 1 && replacementStrings.count == 1
                ? (affectedRanges[0].rangeValue.length, replacementStrings[0]) : (0, nil)
        }
        return allowed
    }

    /// The change being made: how many characters it replaces and by what (nil: several places at once).
    private var pendingChange: (replaced: Int, by: String?)?

    override func didChangeText() {
        let change = pendingChange
        pendingChange = nil
        super.didChangeText()
        editWasAnnounced = false
        if let edited = unannouncedEdit {
            unannouncedEdit = nil
            separateBreaks(around: edited)
        }
        updateCompletion(after: change)
    }

    /// Typing a character of a word opens or narrows the list, deleting narrows or widens it, anything else closes it.
    private func updateCompletion(after change: (replaced: Int, by: String?)?) {
        MainActor.assumeIsolated {
            let completion = CompletionController.shared
            guard let change, let string = change.by, !hasMarkedText(), undoManager.map({ !$0.isUndoing && !$0.isRedoing }) ?? true
            else { return completion.close(for: self) }
            if string.isEmpty, change.replaced > 0 { return completion.deleted(in: self) }
            let units = Array(string.utf16)
            let word = WordCollector(language: options.language)
            guard string.count == 1, units.allSatisfy(word.isWordCharacter) else { return completion.close(for: self) }
            completion.typed(in: self)
        }
    }

    /// ⌥⎋ and F5. The system sends the same for Esc, which must not open the list.
    override func complete(_ sender: Any?) {
        if isCancelling { return }
        MainActor.assumeIsolated { CompletionController.shared.request(in: self) }
    }

    private var isCancelling = false

    /// With the cursor in a table its cell has the focus. Not at once: this is called in the middle of a change of focus.
    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        if isInTableCell { DispatchQueue.main.async { [weak self] in self?.decorations?.takeFocus() } }
        decorations?.focusChanged()
        return true
    }

    override func resignFirstResponder() -> Bool {
        MainActor.assumeIsolated { CompletionController.shared.close(for: self) }
        decorations?.focusChanged()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        MainActor.assumeIsolated { CompletionController.shared.close(for: self) }
        super.viewWillMove(toWindow: newWindow)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            if let window { NotificationCenter.default.removeObserver(self, name: name, object: window) }
            if let newWindow { NotificationCenter.default.addObserver(self, selector: #selector(windowKeyChanged), name: name, object: newWindow) }
        }
    }

    /// The system draws only its own selection again.
    @objc private func windowKeyChanged() {
        if hasMultiSelection { needsDisplay = true }
        decorations?.focusChanged()
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        finishComposition(unlessIn: replacementRange)
        // The first letter of an input method under a table: its text must not become a row.
        if !hasMarkedText(), let (above, below) = breaksUnderTable(at: self.selectedRange()) {
            let caret = self.selectedRange().location + above.delta
            apply(below.map { above.range == $0.range ? [TextEdit(above.range, above.replacement + $0.replacement)] : [above, $0] } ?? [above],
                  selection: [NSRange(location: caret, length: 0)], actionName: L("Ввод", "Typing"))
        }
        let marked = hasMarkedText() ? markedRange() : self.selectedRange()
        let replaced = replacementRange.location == NSNotFound ? marked : replacementRange
        examine([replaced])
        if composition == nil { composition = (replaced.location, text.length - NSMaxRange(replaced)) }
        composing { super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange) }
    }

    override func unmarkText() { composing { super.unmarkText() } }

    /// Accepts the unfinished text of an input method or a dead key as it is. Any other change of the text needs this
    /// first: the input would go on at its old place, which may be the middle of a CRLF by then. No character changes.
    func finishComposition() {
        shiftsOfComposition = decorations?.finishCellComposition() ?? []
        guard hasMarkedText() else { return }
        inputContext?.discardMarkedText()
        unmarkText()
    }

    /// The unfinished text of a cell is not in the document. Accepting it moves what is after it: the places the caller has are
    /// those of the text before.
    private var shiftsOfComposition: [TextEdit] = []

    private func afterComposition(_ r: NSRange) -> NSRange {
        guard let e = shiftsOfComposition.first else { return r }
        func moved(_ at: Int) -> Int { at >= NSMaxRange(e.range) && at > e.range.location ? at + e.delta : at }
        let start = moved(r.location)
        return NSRange(location: start, length: max(0, moved(NSMaxRange(r)) - start))
    }

    /// An insertion at `range`, away from the unfinished text, is such a change too.
    private func finishComposition(unlessIn range: NSRange) {
        guard range.location != NSNotFound, hasMarkedText() else { return }
        let marked = markedRange()
        if range.location < marked.location || NSMaxRange(range) > NSMaxRange(marked) { finishComposition() }
    }

    // MARK: A CR next to a LF
    //
    // A lone CR and a lone LF that an edit puts together would read as one CRLF (`LineBreakRule`). Our own edits follow
    // the rule in `apply`. An edit of AppKit is refused in `shouldChangeText`, and the changed one is made instead. An
    // input method, or an edit nobody announced, is checked when it is over. Undo and redo are literal.

    /// An edit made by `apply`.
    private var isApplying = false
    /// All its replacements, in the text before it: the storage reports only the range from the first to the last.
    private(set) var editsBeingApplied: [TextEdit]?
    private var editWasAnnounced = false
    private var unannouncedEdit: NSRange?
    /// An input method composes: where its text starts and how much text follows it.
    private var composition: (start: Int, tail: Int)?
    private var composingCalls = 0

    private var isInHistory: Bool { undoManager?.isUndoing == true || undoManager?.isRedoing == true }

    /// True: the edit would have joined breaks, and another one was made in its place.
    private func separatesBreaks(_ ranges: [NSRange], _ replacements: [String]) -> Bool {
        guard !isApplying, composition == nil, !isInHistory, ranges.count == replacements.count, !ranges.isEmpty else { return false }
        let edits = zip(ranges, replacements).map { TextEdit($0, $1) }
        guard LineBreakRule.adjust(edits, in: text) != edits else { return false }
        // The rule keeps the length: the caret is where it would be, after the new text. A move inside the window first
        // puts the text in and then takes it from its old place; the caret stays with the text.
        let edit = edits[0], length = edit.replacement.utf16.count
        var caret = edit.range.location + length
        if length == 0, let end = droppedEnd {
            caret = end >= NSMaxRange(edit.range) ? end - edit.range.length : min(end, edit.range.location)
        }
        apply(edits, selection: [NSRange(location: caret, length: 0)])
        return true
    }

    /// The characters changed; `edited` is in the new text.
    func textWasEdited(_ edited: NSRange) {
        if !isApplying, !editWasAnnounced, composition == nil, !isInHistory { unannouncedEdit = edited }
    }

    private func composing(_ call: () -> Void) {
        composingCalls += 1
        call()
        composingCalls -= 1
        guard composingCalls == 0, !hasMarkedText(), let c = composition else { return }
        composition = nil
        let end = text.length - c.tail
        if c.start <= end { separateBreaks(around: NSRange(location: c.start, length: end - c.start)) }
    }

    /// The same rule after the fact: `inserted` stands where two breaks may have met.
    private func separateBreaks(around inserted: NSRange) {
        var a = inserted.location, b = NSMaxRange(inserted)
        guard b <= text.length, isInsideCRLF(a) || isInsideCRLF(b) else { return }
        func isBreak(_ i: Int) -> Bool { text.character(at: i) == 0x0A || text.character(at: i) == 0x0D }
        while a > 0, isBreak(a - 1) { a -= 1 }
        while b < text.length, isBreak(b) { b += 1 }
        let around = NSRange(location: a, length: b - a)
        let pieces = [NSRange(location: a, length: inserted.location - a), inserted,
                      NSRange(location: NSMaxRange(inserted), length: b - NSMaxRange(inserted))]
        let ordered = LineBreakRule.join(pieces.map(text.substring))
        guard ordered != text.substring(with: around) else { return }
        apply([TextEdit(around, ordered)], selection: [selectedRange()], scrolls: false, literal: true)
    }

    func isInsideCRLF(_ i: Int) -> Bool {
        i > 0 && i < text.length && text.character(at: i) == 0x0A && text.character(at: i - 1) == 0x0D
    }

    private func examine(_ ranges: [NSRange]) {
        guard isHorizontallyResizable, let manager = textLayoutManager, let content = manager.textContentManager
        else { return }
        editWasExamined = true
        let widest = widestWidth(manager)
        guard !widestMayShorten, widest > visibleWidth else { return }
        // Measuring a huge edit would cost a layout of its own.
        guard ranges.count <= 1000, ranges.reduce(0, { $0 + $1.length }) <= 100_000 else {
            widestMayShorten = true
            return
        }
        // By layout fragments, not by the paragraphs of `text`: a very long line is one paragraph there, but TextKit
        // has it in pieces, and only the edited ones matter.
        for range in ranges {
            guard let start = content.location(content.documentRange.location, offsetBy: range.location),
                  let end = content.location(start, offsetBy: range.length) else { continue }
            var first = true
            manager.enumerateTextLayoutFragments(from: start, options: [.ensuresLayout]) { fragment in
                // The fragment with the start of the range, then those that begin inside it.
                guard first || fragment.rangeInElement.location.compare(end) == .orderedAscending else { return false }
                first = false
                self.paragraphsMeasured += 1
                let width = self.textContainerInset.width + fragment.layoutFragmentFrame.maxX + self.lineEndingMargin
                if width >= widest - 1 { self.widestMayShorten = true }
                return !self.widestMayShorten
            }
            if widestMayShorten { return }
        }
    }

    /// The visible text was laid out: its lines may have moved although the scroll position is the same.
    var onLayout: (() -> Void)?

    /// The wrapped text is about to get another width, and it was laid out for that width (see `EditorController+Width`).
    var beforeWrapWidthChange: (() -> Void)?
    var afterWrapWidthChange: (() -> Void)?
    var afterLayoutOfSameWidth: (() -> Void)?
    /// Set from the change of the width to the layout that follows.
    var topToPutBack: TopRow?
    /// The last one put back; it counts while that row is at the top of the screen.
    var keptTop: TopRow?

    /// The stock property lays out the whole text to find the place of the container; ours never moves.
    override var textContainerOrigin: NSPoint { NSPoint(x: column?.origin ?? textContainerInset.width, y: textContainerInset.height) }

    /// Rows of text as they were drawn last, from top to bottom (see `DrawnRow`).
    private(set) var drawnRows: [DrawnRow] = []
    private(set) var isLayingOut = false

    override func layout() {
        // The line numbers may have got another width.
        if isHorizontallyResizable { fitMargin() }
        isLayingOut = true
        defer { isLayingOut = false }
        super.layout()
        updateViewportWidth()
        recordDrawnRows()
        if topToPutBack != nil { afterWrapWidthChange?() } else if keptTop != nil { afterLayoutOfSameWidth?() }
        onLayout?()
    }

    /// Draws the text at the current scroll position now.
    func layoutViewport() {
        let nested = isLayingOut
        isLayingOut = true
        defer { isLayingOut = nested }
        textLayoutManager?.textViewportLayoutController.layoutViewport()
        recordDrawnRows()
    }

    /// How many times the system got all of the visible text with its attributes (tests).
    private(set) var visibleTextsToCheck = 0

    /// After every layout of the visible text AppKit asks for all of it with all of its attributes, to check spelling and
    /// the like. It does so also when nothing is to be checked, and with syntax colors reading them took more than half of
    /// the work from a key to the letter on the screen. While the checks are off it gets the same text without attributes.
    /// It must get the text: a check switched on in the context menu starts with the one from the last layout. Outside of
    /// the layout AppKit asks for the paragraph of the caret, or for a command of the menu, and gets everything.
    override func annotatedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        if isLayingOut {
            if !Self.isAnythingChecked(enabledTextCheckingTypes), range.location <= text.length {
                let r = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
                actualRange?.pointee = r
                return NSAttributedString(string: text.substring(with: r))
            }
            visibleTextsToCheck += 1
        }
        return super.annotatedSubstring(forProposedRange: range, actualRange: actualRange)
    }

    /// A moment after the layout AppKit checks the text it got, also when nothing is to be checked. On macOS 15 the first
    /// time makes the spell checker, with its menus and services, on the main thread: the window stands still meanwhile.
    override func checkText(in range: NSRange, types checkingTypes: NSTextCheckingTypes, options: [NSSpellChecker.OptionKey: Any] = [:]) {
        guard Self.isAnythingChecked(checkingTypes) else { return }
        super.checkText(in: range, types: checkingTypes, options: options)
    }

    /// Finding the language of the text is always on, but only the other checks use it.
    private static func isAnythingChecked(_ types: NSTextCheckingTypes) -> Bool {
        types & ~NSTextCheckingResult.CheckingType.orthography.rawValue != 0
    }

    private func recordDrawnRows() {
        let hadLook = drawnRows.contains { $0.look != nil }
        drawnRows = DrawnRow.rows(of: self)
        if let decorations {
            // The blocks are drawn by the view, not by the paragraphs.
            if hadLook || column != nil || drawnRows.contains(where: { $0.look != nil }) { needsDisplay = true }
            decorations.placeViews()
        }
        numbers?.needsDisplay = true
    }

    private var numbers: LineNumberRuler? { enclosingScrollView?.verticalRulerView as? LineNumberRuler }

    /// Until the changed text is drawn, the rows keep their places and move to the new offsets.
    func moveDrawnRows(byEdit edited: NSRange, changeInLength delta: Int) {
        drawnRows = drawnRows.compactMap { $0.moved(byEdit: edited, changeInLength: delta) }
    }

    /// What is on the screen: rows that touch the visible part of the view. The one source for colors, line numbers
    /// and plugins. A place in `NSTextLayoutManager` is not: TextKit keeps correcting its estimates of the text above,
    /// and the text already drawn does not move with them.
    func visibleRows() -> ArraySlice<DrawnRow> {
        let visible = visibleRect
        // During an edit TextKit must not lay anything out (it raises an exception): the rows are the ones before the edit.
        if !isLayingOut, textStorage?.editedMask.isEmpty ?? true {
            if needsLayout { layoutSubtreeIfNeeded() }
            // Scrolled, and not drawn there yet.
            let top = drawnRows.first, bottom = drawnRows.last
            if top.map({ $0.range.location > 0 && $0.minY > visible.minY }) ?? true
                || bottom.map({ NSMaxRange($0.range) < text.length && $0.bottom < visible.maxY }) ?? true { layoutViewport() }
        }
        return rows(in: visibleRect)
    }

    /// The same without drawing anything new.
    func rows(in rect: NSRect) -> ArraySlice<DrawnRow> {
        // Half a point inside: a row whose last pixels touch the edge is not visible.
        let first = drawnRows.firstIndex { $0.maxY > rect.minY + 0.5 } ?? drawnRows.endIndex
        let end = drawnRows[first...].firstIndex { $0.minY >= rect.maxY - 0.5 } ?? drawnRows.endIndex
        return drawnRows[first..<end]
    }

    func updateViewportWidth() {
        guard isHorizontallyResizable, let manager = textLayoutManager else { return }
        let edited = widthMayShrink, shortened = widestMayShorten
        widthMayShrink = false
        if edited {
            widestMayShorten = false
            editWasExamined = false
        }
        guard let required = viewportTextWidth() else { return }
        let available = visibleWidth
        // Grow in small steps so typing into the widest line does not resize the view per key.
        func steps(_ width: CGFloat) -> CGFloat { width > available ? ceil(width / 64) * 64 : 0 }
        if edited, shortened, required < widestWidth(manager) {
            usageIsStale = true
            knownWidth = required
        } else if usageIsStale {
            knownWidth = max(knownWidth, required)
        }
        viewportWidth = steps(required)
        // Narrowed only when a width is gone: while scrolling the widest known line changes and the text would jump,
        // and AppKit would undo a narrowing it has no reason for, laying paragraphs out on every key.
        var width = max(frame.width, viewportWidth)
        if edited, widthMustRefit || shortened && usageIsStale {
            width = max(available, viewportWidth, usageIsStale ? steps(knownWidth) : usedWidth(manager))
        }
        if edited { widthMustRefit = false }
        if width != frame.width {
            super.setFrameSize(NSSize(width: width, height: frame.height))
        }
    }

    /// Width the lines on the screen need. Only inspects fragments TextKit already laid out for this viewport.
    private func viewportTextWidth() -> CGFloat? {
        guard let manager = textLayoutManager, let viewport = manager.textViewportLayoutController.viewportRange
        else { return nil }
        var right: CGFloat = 0
        manager.enumerateTextLayoutFragments(from: viewport.location) { fragment in
            guard fragment.rangeInElement.location.compare(viewport.endLocation) == .orderedAscending else {
                return false
            }
            right = max(right, fragment.layoutFragmentFrame.maxX)
            return true
        }
        return textContainerInset.width + right + lineEndingMargin
    }

    private func usedWidth(_ manager: NSTextLayoutManager) -> CGFloat {
        ceil(manager.usageBoundsForTextContainer.maxX + textContainerInset.width + lineEndingMargin)
    }

    private func widestWidth(_ manager: NSTextLayoutManager) -> CGFloat {
        usageIsStale ? knownWidth : usedWidth(manager)
    }

    /// Of the text with a view under its last line: AppKit does not count that room when nothing but it has changed. 0: AppKit
    /// knows better.
    var leastHeight: CGFloat = 0 {
        didSet {
            guard leastHeight != oldValue else { return }
            let wasHeld = oldValue >= frame.height - 0.5
            // It is set in the middle of a layout: another size there leaves the text without its drawing.
            DispatchQueue.main.async { [weak self] in self?.fitLeastHeight(wasHeld: wasHeld) }
        }
    }

    private func fitLeastHeight(wasHeld: Bool) {
        if leastHeight > frame.height {
            setFrameSize(NSSize(width: frame.width, height: leastHeight))
        } else if wasHeld, let manager = textLayoutManager {
            // Nobody else makes it lower. The usage bounds may still have the room that is gone; the last paragraph knows its place.
            var used: CGFloat = 0
            manager.enumerateTextLayoutFragments(from: manager.documentRange.endLocation, options: [.reverse, .ensuresLayout]) {
                used = $0.layoutFragmentFrame.maxY
                return false
            }
            setFrameSize(NSSize(width: frame.width, height: max(leastHeight, used + 2 * textContainerInset.height, enclosingScrollView?.contentSize.height ?? 0)))
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        var size = newSize
        size.height = max(size.height, leastHeight)
        if !isHorizontallyResizable, !isFittingMargin {
            let fits = columnLimit.map { fittingColumn($0) == column } ?? (fittingMargin == margin)
            if newSize.width != frame.width || !fits { beforeWrapWidthChange?() }
            if !fits { fitMargin() }
        }
        if isHorizontallyResizable {
            if usageIsStale {
                // AppKit sizes the view by the usage bounds.
                let known = knownWidth > visibleWidth ? ceil(knownWidth / 64) * 64 : 0
                size.width = max(visibleWidth, viewportWidth, known)
            } else {
                size.width = max(size.width, viewportWidth)
                if let manager = textLayoutManager {
                    // AppKit narrows to the lines on screen after a deletion, and a long line elsewhere loses its
                    // scroll. Invisibles add a margin, derived from the text, never from a previously padded frame.
                    let used = usedWidth(manager)
                    size.width = max(size.width, lineEndingMargin > 0 ? used : min(used, frame.width))
                }
            }
        }
        super.setFrameSize(size)
    }

    // Without wrapping the view is only as wide as the lines shown so far, and AppKit does not scroll at all, up or
    // down either, to a place outside of it. So the view gets wide enough first.
    override func scrollRangeToVisible(_ range: NSRange) {
        topToPutBack = nil // somebody wants another place
        if textStorage?.editedMask.isEmpty ?? true, isInTableCell, range.length <= Self.listBackgroundThreshold {
            decorations?.flush()
            // The table may not be on the screen yet.
            if let rect = decorations?.caretRectInTable(at: NSMaxRange(range)), !needsLayout || rect.intersects(visibleRect) { scrollToVisible(rect.insetBy(dx: -4, dy: -6)); return }
            super.scrollRangeToVisible(NSRange(location: tableCell?.range.location ?? range.location, length: 0))
            layoutViewport()
            if let rect = decorations?.caretRectInTable(at: NSMaxRange(range)) { scrollToVisible(rect.insetBy(dx: -4, dy: -6)) }
            return
        }
        // During an edit TextKit must not lay anything out.
        guard isHorizontallyResizable, textStorage?.editedMask.isEmpty ?? true, NSMaxRange(range) <= text.length,
              let start = laidOutCaretRect(at: range.location) else { return super.scrollRangeToVisible(range) }
        // The end too, when it is near and on the same row (a match of a search).
        var end = start
        if range.length > 0, range.length <= ZSoftPiece, let r = laidOutCaretRect(at: NSMaxRange(range)),
           abs(r.minY - start.minY) < 1 { end = r }
        widen(toShow: end.maxX)
        let before = enclosingScrollView?.contentView.bounds.minX ?? 0
        super.scrollRangeToVisible(range)
        // AppKit scrolls left just as far as the caret: at the start of a line the margin would stay hidden.
        if let scrollView = enclosingScrollView {
            let clip = scrollView.contentView, x = frame.minX - clip.contentInsets.left
            if clip.bounds.minX < before, clip.bounds.minX > x, clip.bounds.minX - x <= margin {
                clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
                scrollView.reflectScrolledClipView(clip)
            }
        }
        scrollSideways(from: frame.minX + start.minX, to: frame.minX + end.maxX)
    }

    private func laidOutCaretRect(at location: Int) -> NSRect? {
        guard let manager = textLayoutManager, let content = manager.textContentManager,
              let place = content.location(content.documentRange.location, offsetBy: location) else { return nil }
        manager.ensureLayout(for: NSTextRange(location: place))
        return caretRect(at: location)
    }

    private func widen(toShow x: CGFloat) {
        let required = x + textContainerInset.width + lineEndingMargin
        guard required > frame.width else { return }
        if usageIsStale { knownWidth = max(knownWidth, required) }
        viewportWidth = max(viewportWidth, ceil(required / 64) * 64)
        super.setFrameSize(NSSize(width: viewportWidth, height: frame.height))
    }

    /// Shows what is between `minX` and `maxX`, in the clip view's coordinates, when AppKit left it outside of the screen.
    private func scrollSideways(from minX: CGFloat, to maxX: CGFloat) {
        guard let scrollView = enclosingScrollView else { return }
        let clip = scrollView.contentView, width = visibleWidth
        let left = clip.bounds.minX + clip.contentInsets.left, right = left + width
        // Something longer than the screen is shown when a part of it is.
        let fits = maxX - minX <= width
        if fits ? minX >= left - 0.5 && maxX <= right + 0.5 : minX < right && maxX > left { return }
        var target: CGFloat
        if maxX <= frame.minX + width {
            target = frame.minX // the start of the lines, whole
        } else if minX >= right || maxX <= left {
            target = fits ? (minX + maxX - width) / 2 : minX - width / 4 // far away: in the middle
        } else {
            target = minX < left || !fits ? minX : maxX - width
        }
        target = max(frame.minX, min(target, frame.maxX - width))
        clip.scroll(to: NSPoint(x: target - clip.contentInsets.left, y: clip.bounds.minY))
        scrollView.reflectScrolledClipView(clip)
    }

    /// Active rectangular selection, if any. While it is set the native selection is a caret at its head.
    private(set) var block: BlockSelection?
    /// Additional carets/selections added with ⌘+click (the native selection is the primary one).
    private(set) var extraRanges: [NSRange] = []
    private var changingSelectionInternally = false
    /// A triple click is being tracked.
    private var selectingLines = false

    var hasMultiSelection: Bool { block != nil || !extraRanges.isEmpty }

    /// The live text, for reading only. `string` would bridge (and copy) the whole text on every call.
    var text: NSString { (textStorage as! ZSoftTextStorage).rawText as! NSString }

    /// TextKit has the line with this range (without its break) in pieces: a very long one, or one with a very long character.
    func isInPieces(_ line: NSRange) -> Bool { (textStorage as! ZSoftTextStorage).dividesLine(line) }

    private var columns: Columns { Columns(tabWidth: options.tabWidth) }
    var blockEditor: BlockEditor { BlockEditor(text: text, lines: lineIndex, columns: columns, lineEnding: lineEnding) }
    var lineOps: LineOperations { LineOperations(text: text, lines: lineIndex, lineEnding: lineEnding) }
    var autoIndent: AutoIndent {
        AutoIndent(text: text, lines: lineIndex, style: options.indent, tabWidth: options.tabWidth, language: options.language,
                   lineEnding: lineEnding)
    }

    // MARK: Drag and drop of files

    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                       options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls ?? []
    }

    /// Text cannot be dropped on a grid: it would go in front of the whole table.
    private func isOverTable(_ info: NSDraggingInfo) -> Bool {
        decorations?.widget(at: convert(info.draggingLocation, from: nil))?.kind == .table
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? super.draggingEntered(sender) : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard fileURLs(sender).isEmpty else { return .copy }
        return isOverTable(sender) ? [] : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(sender)
        guard !urls.isEmpty else {
            if isOverTable(sender) { return false }
            isDropping = true
            dropsOwnText = sender.draggingSource is ZTextView
            defer { (isDropping, dropsOwnText, droppedEnd) = (false, false, nil) }
            return super.performDragOperation(sender)
        }
        onDropFiles?(urls)
        return true
    }

    // MARK: Batch edits

    /// Applies non-overlapping edits as one undoable change and selects `selection` afterwards, scrolling to it unless
    /// `scrolls` is false. The edits follow `LineBreakRule` unless they are `literal` (replace, converting line breaks).
    @discardableResult
    func apply(_ edits: [TextEdit], selection: [NSRange]? = nil, actionName: String? = nil, scrolls: Bool = true,
               literal: Bool = false) -> Bool {
        finishComposition()
        let selection = selection?.map(afterComposition)
        var sorted = edits.map { TextEdit(afterComposition($0.range), $0.replacement) }.sorted { $0.range.location < $1.range.location }
        shiftsOfComposition = []
        if !literal { sorted = LineBreakRule.adjust(sorted, in: text) }
        guard !sorted.isEmpty, let storage = textStorage else { return false }
        breakUndoCoalescing()
        let before = selectedRange()
        undoManager?.beginUndoGrouping()
        isApplying = true
        defer {
            isApplying = false
            undoManager?.endUndoGrouping()
        }
        // Ahead of `shouldChangeText`, which registers the undo of the text: this entry has to run after it.
        if isEditable { recordSelection(before, restoredBy: .undo) }
        guard shouldChangeText(inRanges: sorted.map { NSValue(range: $0.range) },
                               replacementStrings: sorted.map(\.replacement)) else { return false }
        let attrs = typingAttributes
        editsBeingApplied = sorted
        storage.beginEditing()
        for e in sorted.reversed() {
            storage.replaceCharacters(in: e.range, with: NSAttributedString(string: e.replacement, attributes: attrs))
        }
        storage.endEditing()
        editsBeingApplied = nil
        // A command, not typing, even when it puts one character.
        pendingChange = nil
        didChangeText()
        breakUndoCoalescing()
        if let actionName { undoManager?.setActionName(actionName) }
        if let selection, !selection.isEmpty {
            internalSelection(selection.map { NSValue(range: $0) })
            if scrolls { reveal(selection[0]) }
        }
        recordSelection(selectedRange(), restoredBy: .redo)
        return true
    }

    /// Replaces characters by as many others. The selection, the block, the carets and the scroll position stay.
    func replaceInPlace(_ edit: TextEdit, actionName: String) {
        replace(edit, actionName: actionName) { $0 }
    }

    /// Replaces characters and keeps the scroll position. The selection, the block and the carets stay at their places in
    /// the text; `moved` tells where the edit moves an offset.
    func replace(_ edit: TextEdit, actionName: String, moved: (Int) -> Int) {
        func after(_ r: NSRange) -> NSRange {
            let start = moved(r.location)
            return NSRange(location: start, length: max(0, moved(NSMaxRange(r)) - start))
        }
        let block = self.block, extra = extraRanges.map(after)
        apply([edit], selection: [after(selectedRange())], actionName: actionName, scrolls: false)
        guard block != nil || !extra.isEmpty else { return }
        self.block = block
        extraRanges = extra
        multiSelectionChanged()
    }

    /// Scrolls to a selection, unless it is so large that finding its place would lay out the whole of it (tens of
    /// seconds for a 50 MB file). The view stays where it is then.
    private func reveal(_ range: NSRange) {
        if range.length <= Self.listBackgroundThreshold { scrollRangeToVisible(range) }
    }

    private enum HistoryStep { case undo, redo }

    /// Keeps the selection in the undo history of an edit: ⌘Z brings back the one from before it, ⇧⌘Z the one after it.
    /// Registered around the text change, so on undo the "before" entry runs after the text is restored, and on redo
    /// the "after" entry runs after the text is changed again. Only the primary selection is kept.
    private func recordSelection(_ range: NSRange, restoredBy step: HistoryStep) {
        undoManager?.registerUndo(withTarget: self) { view in
            if let manager = view.undoManager, step == .undo ? manager.isUndoing : manager.isRedoing {
                view.decorations?.historyEdit = nil // the caret is where it was
                let location = min(range.location, view.text.length)
                view.selectExactly(NSRange(location: location, length: min(range.length, view.text.length - location)))
                view.reveal(view.selectedRange())
            }
            view.recordSelection(range, restoredBy: step)
        }
    }

    private func internalSelection(_ ranges: [NSValue]) {
        changingSelectionInternally = true
        selectedRanges = ranges
        changingSelectionInternally = false
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        if !changingSelectionInternally, hasMultiSelection {
            block = nil
            extraRanges = []
            multiSelectionChanged()
        }
        var ranges = ranges
        if decorations?.cellEditor?.isComposing == true {
            finishComposition()
            ranges = ranges.map { NSValue(range: afterComposition($0.rangeValue)) }
            shiftsOfComposition = []
        }
        let old = ranges.count == 1 && selectedRanges.count == 1 ? selectedRange() : nil
        ranges = ranges == selectedRanges ? ranges : ranges.map { NSValue(range: outsideCRLF($0.rangeValue, from: old)) }
        let hadHalf = halfBreaks
        super.setSelectedRanges(selectingLines ? wholeLinesInPieces(ranges) : ranges, affinity: affinity, stillSelecting: stillSelecting)
        decorations?.caretMoved()
        // While a change is made the caret moves ahead of `didChangeText`, which looks at it.
        if pendingChange == nil { MainActor.assumeIsolated { CompletionController.shared.selectionChanged(in: self) } }
        if hadHalf != halfBreaks { needsDisplay = true }
    }

    private var selectsHalves = false

    /// Selects a match, which may be one half of a CRLF. Nothing else can select a half.
    func selectExactly(_ range: NSRange) {
        selectsHalves = true
        setSelectedRange(range)
        selectsHalves = false
    }

    /// The same, and a table with the match shows its source.
    func selectMatch(_ range: NSRange) {
        decorations?.selectingMatch(range)
        selectExactly(range)
        decorations?.selectionChanged()
    }

    /// A CRLF is one character, and no end of a selection stays inside it. ⇧← and ⇧→ of AppKit take a pair from the
    /// selection by halves: such an end goes on to the other side. Any other goes before the pair, and a half alone
    /// becomes the pair.
    private func outsideCRLF(_ r: NSRange, from old: NSRange?) -> NSRange {
        // An input method keeps its own places until it is done.
        guard composition == nil, r.length == 0 || !(selectsHalves || changingSelectionInternally) else { return r }
        var a = r.location, b = NSMaxRange(r)
        let insideA = isInsideCRLF(a), insideB = isInsideCRLF(b)
        guard insideA || insideB else { return r }
        guard r.length > 0 else { return NSRange(location: a - 1, length: 0) }
        let shrinks = old.map { $0.length > r.length && NSIntersectionRange($0, r) == r } ?? false
        if insideA { a += shrinks && old?.location == a - 1 ? 1 : -1 }
        if insideB { b += old.map(NSMaxRange) == b - 1 ? 1 : -1 }
        return a >= b && !shrinks ? NSRange(location: a, length: 2) : NSRange(location: a, length: max(0, b - a))
    }

    /// Selected CRs of a CRLF, without its LF: for the system they have no width.
    private var halfBreaks: [NSRange] {
        guard block == nil else { return [] }
        return allRanges.filter { $0.length == 1 && isInsideCRLF(NSMaxRange($0)) }
    }

    private func multiSelectionChanged() {
        MainActor.assumeIsolated { CompletionController.shared.close(for: self) }
        needsDisplay = true
        onMultiSelectionChange?()
    }

    // MARK: Block selection

    /// Line and visual column of a character location.
    func lineColumn(of location: Int) -> (line: Int, column: Int) {
        let line = lineIndex.line(at: location)
        return (line, columns.column(of: location, lineStart: lineIndex.start(ofLine: line), in: text))
    }

    func setBlock(_ b: BlockSelection?) {
        block = b
        extraRanges = []
        if let b {
            let r = lineIndex.contentRange(ofLine: min(b.headLine, lineIndex.lineCount - 1))
            let loc = columns.location(forColumn: b.headColumn, lineStart: r.location, lineEnd: NSMaxRange(r), in: text).location
            internalSelection([NSValue(range: NSRange(location: loc, length: 0))])
            scrollRangeToVisible(NSRange(location: loc, length: 0))
        }
        multiSelectionChanged()
    }

    /// Block selection text (rows joined by the current line ending).
    var blockText: String? { block.map { blockEditor.copyText($0) } }

    /// The real piece of every line covered by the block (plugins).
    var blockSegments: [NSRange] { block.map { blockEditor.segments($0).map(\.range) } ?? [] }

    /// Primary selection plus extra carets, as plugins see them.
    var allSelectionRanges: [NSRange] { [selectedRange()] + extraRanges }

    /// Sets several selections at once (the first is the primary one).
    func setSelections(_ ranges: [NSRange]) {
        guard let first = ranges.first else { return }
        block = nil
        internalSelection([NSValue(range: first)])
        extraRanges = Array(ranges.dropFirst())
        multiSelectionChanged()
        scrollRangeToVisible(first)
    }

    /// Number of characters covered by the block, for the status bar.
    var blockCharacterCount: Int { block.map { blockEditor.segments($0).reduce(0) { $0 + $1.range.length } } ?? 0 }

    private func applyBlock(_ result: (edits: [TextEdit], selection: BlockSelection), actionName: String) {
        if !result.edits.isEmpty { apply(result.edits, actionName: actionName) }
        setBlock(result.selection)
    }

    private func applyCarets(_ result: (edits: [TextEdit], carets: [Int]), actionName: String) {
        guard !result.edits.isEmpty else { return }
        let ranges = result.carets.map { NSRange(location: $0, length: 0) }
        apply(result.edits, selection: [ranges[0]], actionName: actionName)
        extraRanges = Array(ranges.dropFirst())
        multiSelectionChanged()
    }

    /// Primary plus extra selections, for multi-caret editing.
    private var allRanges: [NSRange] { [selectedRange()] + extraRanges }

    /// Point → (line, visual column), counting virtual columns past the end of the line.
    private func blockPosition(at viewPoint: NSPoint) -> (line: Int, column: Int) {
        let idx = characterIndexForInsertion(at: viewPoint)
        let line = lineIndex.line(at: min(idx, text.length))
        let content = lineIndex.contentRange(ofLine: line)
        let loc = min(idx, NSMaxRange(content))
        var col = columns.column(of: loc, lineStart: content.location, in: text)
        if loc == NSMaxRange(content), let end = caretRect(at: loc) {
            let extra = (viewPoint.x - end.minX) / spaceWidth
            if extra > 0.5 { col += Int(extra.rounded()) }
        }
        return (line, col)
    }

    var spaceWidth: CGFloat {
        let f = font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        return max(1, (" " as NSString).size(withAttributes: [.font: f]).width)
    }

    override func mouseDown(with event: NSEvent) {
        guard let decorations else { trackMouse(from: event); return }
        // The text does not move under the pointer while the button is down.
        decorations.holdingReveal { trackMouse(from: event) }
    }

    private func trackMouse(from event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let point = convert(event.locationInWindow, from: nil)
        MainActor.assumeIsolated { CompletionController.shared.close(for: self) }
        if flags == .option || flags == [.option, .shift] {
            window?.makeFirstResponder(self)
            trackBlockSelection(from: event, start: point, extend: flags.contains(.shift))
            return
        }
        if flags == .command, event.clickCount == 1 {
            window?.makeFirstResponder(self)
            addCaret(at: outsideHidden(characterIndexForInsertion(at: point), near: point))
            return
        }
        if flags.isEmpty, event.clickCount == 2, numbersWidth > 0, numbers?.selectLine(atNumber: point) == true { return }
        if flags.isEmpty, trackWidget(from: event, at: point) || trackCheckbox(from: event, at: point) { return }
        selectingLines = event.clickCount >= 3
        defer { selectingLines = false }
        super.mouseDown(with: event) // returns when the button is released
        leaveHidden(near: point)
    }

    // MARK: Hidden text

    /// The edge of the hidden text around `location` that is nearer to `point`.
    private func outsideHidden(_ location: Int, near point: NSPoint) -> Int {
        guard let (before, after) = decorations?.edges(around: location, forCaret: true) else { return location }
        guard before != after else { return before }
        guard let a = caretRect(at: before), let b = caretRect(at: after) else { return before }
        return abs(b.minX - point.x) < abs(a.minX - point.x) ? after : before
    }

    /// The mouse puts no end of the selection inside hidden text. A selection takes all of it.
    private func leaveHidden(near point: NSPoint) {
        guard let decorations, !decorations.isEmpty, !hasMultiSelection else { return }
        let r = selectedRange()
        let start = r.length == 0 ? outsideHidden(r.location, near: point) : decorations.edges(around: r.location).before
        let end = r.length == 0 ? start : decorations.edges(around: NSMaxRange(r)).after
        let new = NSRange(location: start, length: end - start)
        if new != r { setSelectedRange(new, affinity: selectionAffinity, stillSelecting: false) }
    }

    /// An arrow key does not stop inside hidden text, but at its far edge.
    private func jumpHidden(from old: NSRange, byRow: Bool) {
        guard let decorations, !decorations.isEmpty, !hasMultiSelection else { return }
        let new = selectedRange()
        guard new != old else { return }
        // The end that moved: the other one was an end before, too.
        let ends = [old.location, NSMaxRange(old)]
        let movedStart = new.length > 0 && ends.contains(NSMaxRange(new)) && !ends.contains(new.location)
        let to = movedStart ? new.location : NSMaxRange(new)
        // Where it came from tells only the direction.
        let from = new.length == 0 && old.length > 0 ? (to <= old.location ? to + 1 : to) : movedStart ? old.location : NSMaxRange(old)
        let stop = decorations.arrowStop(from: from, to: to, byRow: byRow)
        guard stop != to else { return }
        extendSelection(from: new.length == 0 ? stop : movedStart ? NSMaxRange(new) : new.location, to: stop)
    }

    private func extendSelection(from anchor: Int, to end: Int) {
        let r = NSRange(location: min(anchor, end), length: abs(anchor - end))
        setSelectedRange(r, affinity: end < anchor ? .upstream : .downstream, stillSelecting: false)
        jumpedSelection = r.length > 0 ? (r, anchor) : nil
        scrollRangeToVisible(NSRange(location: end, length: 0))
    }

    /// An arrow with ⇧ after a selection that `jumpHidden` made. AppKit does not know which end of it is fixed.
    private func extendJumpedSelection(_ selector: Selector) -> Bool {
        let old = selectedRange()
        guard let (range, anchor) = jumpedSelection, range == old, NSStringFromSelector(selector).hasSuffix("AndModifySelection:") else { return false }
        let end = anchor == old.location ? NSMaxRange(old) : old.location
        setSelectedRange(NSRange(location: end, length: 0))
        super.doCommand(by: selector)
        let new = selectedRange(), to = new.location == end ? NSMaxRange(new) : new.location
        extendSelection(from: anchor, to: decorations?.arrowStop(from: end, to: to, byRow: NSStringFromSelector(selector).hasPrefix("moveUp")) ?? to)
        return true
    }

    private func trackBlockSelection(from event: NSEvent, start: NSPoint, extend: Bool) {
        var anchor = blockPosition(at: start)
        if extend {
            if let b = block { anchor = (b.anchorLine, b.anchorColumn) } else { anchor = lineColumn(of: selectedRange().location) }
        }
        var head = blockPosition(at: start)
        setBlock(BlockSelection(anchorLine: anchor.line, anchorColumn: anchor.column, headLine: head.line, headColumn: head.column))
        while let e = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if e.type == .leftMouseUp { break }
            autoscroll(with: e)
            head = blockPosition(at: convert(e.locationInWindow, from: nil))
            setBlock(BlockSelection(anchorLine: anchor.line, anchorColumn: anchor.column, headLine: head.line, headColumn: head.column))
        }
        // A plain ⌥-click without dragging is just a caret.
        if let b = block, b.lines.count == 1, b.width == 0 {
            let r = lineIndex.contentRange(ofLine: b.headLine)
            let p = columns.location(forColumn: b.headColumn, lineStart: r.location, lineEnd: NSMaxRange(r), in: text)
            if p.virtual == 0 {
                block = nil
                multiSelectionChanged()
                setSelectedRange(NSRange(location: p.location, length: 0))
            }
        }
    }

    /// ⌘+click: adds a caret, or removes it if there already is one there.
    func addCaret(at location: Int) {
        let loc = min(max(0, location), text.length)
        if let b = block {
            // Turn the block into carets first.
            let segs = blockEditor.segments(b)
            block = nil
            internalSelection([NSValue(range: segs.first?.range ?? selectedRange())])
            extraRanges = segs.dropFirst().map(\.range)
        }
        if let i = extraRanges.firstIndex(where: { NSLocationInRange(loc, $0) || $0.location == loc }) {
            extraRanges.remove(at: i)
        } else if NSLocationInRange(loc, selectedRange()) || selectedRange().location == loc {
            guard let first = extraRanges.first else { return }
            extraRanges.removeFirst()
            internalSelection([NSValue(range: first)])
        } else {
            extraRanges.append(NSRange(location: loc, length: 0))
        }
        multiSelectionChanged()
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == [.option, .shift], let key = event.specialKey,
           [.upArrow, .downArrow, .leftArrow, .rightArrow].contains(key) {
            extendBlock(key)
            return
        }
        super.keyDown(with: event)
    }

    /// ⌥⇧ + arrows: grows or shrinks the block from the keyboard (starting at the caret).
    private func extendBlock(_ key: NSEvent.SpecialKey) {
        var b = block ?? {
            let a = lineColumn(of: selectedRange().location)
            return BlockSelection(anchorLine: a.line, anchorColumn: a.column, headLine: a.line, headColumn: a.column)
        }()
        switch key {
        case .upArrow: b.headLine = max(0, b.headLine - 1)
        case .downArrow: b.headLine = min(lineIndex.lineCount - 1, b.headLine + 1)
        case .leftArrow: b.headColumn = max(0, b.headColumn - 1)
        default: b.headColumn += 1
        }
        setBlock(b)
    }

    // MARK: Typing and deleting

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let s = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if replacementRange.location == NSNotFound, !hasMarkedText(), surroundSelection(typing: s) { return }
        if let cell = tableCell, !hasMarkedText(), replacementRange.location == NSNotFound || cell.shown.contains(replacementRange) {
            changeCell(replacementRange.location == NSNotFound ? selectedRange() : replacementRange, to: s)
            return
        }
        if !hasMarkedText(), replacementRange.location == NSNotFound || replacementRange == selectedRange(),
           typeUnderTable(keepsBreaks ? s : withOwnBreaks(s), at: selectedRange()) { return }
        let hasBreak = TextCodec.hasLineBreak(s)
        // Typed and dictated lines get the break of the tab.
        if hasBreak, !keepsBreaks {
            keepingBreaks { insertText(withOwnBreaks(s), replacementRange: replacementRange) }
            return
        }
        if hasMultiSelection, !hasMarkedText(), replacementRange.location == NSNotFound, !hasBreak {
            if let b = block {
                applyBlock(blockEditor.type(s, into: b), actionName: L("Ввод", "Typing"))
            } else {
                applyCarets(MultiCursor.type(s, ranges: allRanges), actionName: L("Ввод", "Typing"))
            }
            return
        }
        if hasMultiSelection { collapseMultiSelection() }
        // A closing bracket typed first on a line takes one indent level off (FR-8).
        if !hasMarkedText(), replacementRange.location == NSNotFound || replacementRange == selectedRange(),
           selectedRange().length == 0,
           let blanks = autoIndent.dedentForClosingBracket(s, caret: selectedRange().location) {
            apply([TextEdit(blanks, s)], selection: [NSRange(location: blanks.location + (s as NSString).length, length: 0)],
                  actionName: L("Ввод", "Typing"))
            return
        }
        finishComposition(unlessIn: replacementRange)
        composing { super.insertText(string, replacementRange: replacementRange) }
        if s == ">" { closeHTMLTag() }
    }

    /// What AppKit does with typed text, without the rules above (`changeCell`).
    func typePlain(_ s: String, at range: NSRange) { keepingBreaks { composing { super.insertText(s, replacementRange: range) } } }
    func typeBackspace() { super.deleteBackward(nil) }

    /// A typed `>` that ends an opening tag adds the closing one after the caret (FR-46).
    private func closeHTMLTag() {
        guard options.closeHTMLTags, options.language?.id == "html", !hasMarkedText(), selectedRange().length == 0,
              let scanner = (delegate as? EditorController)?.scanner else { return }
        let caret = selectedRange().location
        guard caret > 0, let tag = HTMLTags.closingTag(in: text, greaterThanAt: caret - 1, scanner: scanner) else { return }
        apply([TextEdit(NSRange(location: caret, length: 0), tag)], selection: [NSRange(location: caret, length: 0)],
              actionName: L("Ввод", "Typing"))
    }

    /// Dictation programs and other assistive tools insert text this way.
    override func setAccessibilitySelectedText(_ text: String?) {
        super.setAccessibilitySelectedText(text.map(withOwnBreaks))
    }

    /// ⌃T. AppKit takes a CRLF for two characters and tears it, so next to a CR the swap is made here, by the same
    /// rules: the characters around the caret, or the two before it at the end of a line; the caret goes after them.
    override func transpose(_ sender: Any?) {
        func isCR(_ i: Int) -> Bool { i >= 0 && i < text.length && text.character(at: i) == 0x0D }
        func character(at i: Int) -> NSRange {
            if isInsideCRLF(i) { return NSRange(location: i - 1, length: 2) }
            return isInsideCRLF(i + 1) ? NSRange(location: i, length: 2) : text.rangeOfComposedCharacterSequence(at: i)
        }
        let caret = selectedRange().location
        guard isEditable, selectedRange().length == 0, caret > 0 else { super.transpose(sender); return }
        let endsLine = caret == text.length || [0x0A, 0x0D].contains(text.character(at: caret))
        let second = character(at: endsLine ? caret - 1 : caret)
        let first = second.location > 0 ? character(at: second.location - 1) : nil
        guard isCR(caret) || isCR(second.location) || first.map({ isCR($0.location) }) == true else { super.transpose(sender); return }
        guard let first else { return }
        collapseMultiSelection()
        apply([TextEdit(NSUnionRange(first, second), text.substring(with: second) + text.substring(with: first))],
              selection: [NSRange(location: NSMaxRange(second), length: 0)])
    }

    /// The text being inserted already has the breaks it should have.
    private var keepsBreaks = false

    private func keepingBreaks<T>(_ body: () -> T) -> T {
        let old = keepsBreaks
        keepsBreaks = true
        defer { keepsBreaks = old }
        return body()
    }

    private func withOwnBreaks(_ s: String) -> String { TextCodec.convertLineEndings(s, to: lineEnding) ?? s }

    /// ⌃Y brings back what ⌃K removed here.
    override func yank(_ sender: Any?) { keepingBreaks { super.yank(sender) } }

    /// Enter: keeps the indent of the line, adds a level after an opening bracket, works at every caret (FR-5, 6, 9).
    override func insertNewline(_ sender: Any?) {
        if !hasMarkedText(), doCellCommand(#selector(insertNewline(_:))) { return }
        if hasMarkedText() { super.insertNewline(sender); return }
        if block != nil { collapseMultiSelection() }
        if !extraRanges.isEmpty {
            let indent = autoIndent
            var edits: [TextEdit] = []
            var carets: [Int] = []
            var shift = 0
            for r in MultiCursor.normalize(allRanges) {
                let ins = indent.newline(replacing: r)
                edits.append(ins.edit)
                carets.append(r.location + shift + ins.caretOffset)
                shift += ins.edit.delta
            }
            applyCarets((edits, carets), actionName: L("Ввод", "Typing"))
            return
        }
        let sel = selectedRange()
        if continueList(sel) { return }
        let ins = autoIndent.newline(replacing: sel)
        if ins.caretOffset == (ins.edit.replacement as NSString).length {
            insertText(ins.edit.replacement, replacementRange: sel)
        } else {
            apply([ins.edit], selection: [NSRange(location: sel.location + ins.caretOffset, length: 0)], actionName: L("Ввод", "Typing"))
        }
    }

    /// Replaces the blanks at the start of every line with `target`, as one undo step (FR-10).
    @discardableResult
    func convertIndentation(to target: IndentStyle) -> Bool {
        let unitWidth = options.indent.spaceCount ?? options.tabWidth
        let edits = autoIndent.convertLeadingBlanks(to: target, unitWidth: unitWidth)
        guard !edits.isEmpty else { return false }
        collapseMultiSelection()
        return apply(edits, actionName: L("Отступы", "Indentation", context: "undo"))
    }

    override func deleteBackward(_ sender: Any?) {
        if doCellCommand(#selector(deleteBackward(_:))) { return }
        if let b = block { applyBlock(blockEditor.deleteBackward(b), actionName: L("Удаление", "Delete")); return }
        if !extraRanges.isEmpty { applyCarets(MultiCursor.deleteBackward(ranges: allRanges, in: text), actionName: L("Удаление", "Delete")); return }
        let sel = selectedRange()
        if sel.length == 0, typeInList({ $0.backspace(caret: sel.location) }, actionName: L("Удаление", "Delete")) { return }
        // Backspace in the spaces at the start of a line goes back one indent level (FR-7).
        if sel.length == 0, !hasMarkedText(), let e = autoIndent.backspace(caret: sel.location) {
            apply([e], selection: [NSRange(location: e.range.location, length: 0)], actionName: L("Удаление", "Delete"))
            return
        }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        if doCellCommand(#selector(deleteForward(_:))) { return }
        if let b = block { applyBlock(blockEditor.deleteForward(b), actionName: L("Удаление", "Delete")); return }
        if !extraRanges.isEmpty { applyCarets(MultiCursor.deleteForward(ranges: allRanges, in: text), actionName: L("Удаление", "Delete")); return }
        super.deleteForward(sender)
    }

    override func insertTab(_ sender: Any?) {
        if doCellCommand(#selector(insertTab(_:))) { return }
        if hasMultiSelection { insertText(tabText(atColumn: block?.startColumn ?? 0), replacementRange: NSRange(location: NSNotFound, length: 0)); return }
        let sel = selectedRange()
        if sel.length > 0, lineOps.lineSpan(sel).count > 1 || lineOps.coversWholeLines(sel) { indentLines(sender); return }
        if typeInList({ $0.nest(sel, style: options.indent) }, actionName: L("Отступ", "Indent", context: "undo")) { return }
        let col = lineColumn(of: sel.location).column
        insertText(tabText(atColumn: col), replacementRange: sel)
    }

    override func insertBacktab(_ sender: Any?) {
        if doCellCommand(#selector(insertBacktab(_:))) { return }
        let sel = selectedRange()
        if lineOps.lineSpan(sel).count == 1,
           typeInList({ $0.unnest(sel) }, actionName: L("Отступ", "Outdent", context: "undo")) { return }
        outdentLines(sender)
    }

    /// A tab, or spaces up to the next indent level.
    private func tabText(atColumn col: Int) -> String { options.indent.tabInsertion(atColumn: col) }

    func collapseMultiSelection() {
        guard hasMultiSelection else { return }
        block = nil
        extraRanges = []
        multiSelectionChanged()
    }

    override func doCommand(by selector: Selector) {
        // Ahead of the other meanings of Enter, Tab, Esc and the arrows. An input method takes its keys before.
        // The list of completions first, then the fields of a snippet.
        if MainActor.assumeIsolated({ CompletionController.shared.handle(selector, in: self) || snippet?.handle(selector) == true }) { return }
        if doCellCommand(selector) { return }
        if hasMultiSelection {
            if selector == #selector(cancelOperation(_:)) { collapseMultiSelection(); return }
            let name = NSStringFromSelector(selector)
            // Enter keeps the extra carets (FR-9); insertNewline: handles them itself.
            if name.hasPrefix("move") || name.hasPrefix("scroll") || name.hasPrefix("page") {
                collapseMultiSelection()
            }
        }
        if leaveSource(selector) { return }
        isCancelling = selector == #selector(cancelOperation(_:))
        defer { isCancelling = false }
        let name = NSStringFromSelector(selector)
        guard let decorations, name.hasPrefix("move") || name.hasPrefix("page") else { super.doCommand(by: selector); return }
        let wasInSource = decorations.sourceAboveWidget(at: selectedRange().location) != nil
        // The key goes over what is hidden now; its line may be revealed after that.
        let goToTable = decorations.holdingReveal { () -> (() -> Void)? in
            if extendJumpedSelection(selector) { return nil }
            let old = selectedRange(), caret = decorations.hasTables ? caretRect(at: old.location) : nil
            super.doCommand(by: selector)
            let goToTable = enterTable(from: old, caret: caret, by: selector)
            if goToTable == nil { jumpHidden(from: old, byRow: name.hasPrefix("moveUp")) }
            return goToTable
        }
        goToTable?()
        // A view that stood under its source and is in place of it now: the text after it is on another place.
        if wasInSource, selectedRange().length == 0 { scrollRangeToVisible(selectedRange()) }
    }

    // MARK: Clipboard

    override func copy(_ sender: Any?) {
        if let t = blockText {
            let pb = pasteboard
            pb.clearContents()
            pb.declareTypes([.string, .znotesBlock, .znotesText], owner: nil)
            pb.setString(t, forType: .string)
            pb.setString("1", forType: .znotesBlock)
            pb.setString("1", forType: .znotesText)
            return
        }
        if !extraRanges.isEmpty {
            let parts = MultiCursor.normalize(allRanges).map { text.substring(with: $0) }
            // A part may end with a CR: the break after it must not become a half of a CRLF.
            let lines = parts.enumerated().flatMap { $0 == 0 ? [$1] : [lineEnding.sequence, $1] }
            pasteboard.declareTypes([.string, .znotesText], owner: nil)
            pasteboard.setString(LineBreakRule.join(lines), forType: .string)
            pasteboard.setString("1", forType: .znotesText)
            return
        }
        decorations?.cellEditor?.finishComposition()
        guard selectedRange().length > 0 else { if !isInTableCell { super.copy(sender) }; return }
        pasteboard.clearContents()
        writeSelection(to: pasteboard, types: writablePasteboardTypes)
    }

    /// Also for text dragged out of the editor or given to a service.
    @discardableResult
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard super.writeSelection(to: pboard, types: types) else { return false }
        pboard.addTypes([.znotesText], owner: nil)
        pboard.setString("1", forType: .znotesText)
        return true
    }

    private var isDropping = false, dropsOwnText = false
    /// Where the text dropped just now ends.
    private var droppedEnd: Int?

    /// The text on the pasteboard with the breaks it gets here: its own when it comes from znotes, else those of the tab.
    private func string(from pboard: NSPasteboard) -> String? {
        guard let s = pboard.string(forType: .string) else { return nil }
        return dropsOwnText || pboard.types?.contains(.znotesText) == true || !TextCodec.hasLineBreak(s) ? s : withOwnBreaks(s)
    }

    /// Dropped text and the results of services come here.
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard let s = pboard.string(forType: .string), let own = string(from: pboard), !own.utf8.elementsEqual(s.utf8) else {
            return keepingBreaks { super.readSelection(from: pboard, type: type) }
        }
        let converted = NSPasteboard.withUniqueName()
        defer { converted.releaseGlobally() }
        converted.setString(own, forType: .string)
        return keepingBreaks { super.readSelection(from: converted, type: .string) }
    }

    override func cut(_ sender: Any?) {
        if hasMultiSelection {
            copy(sender)
            if block != nil, block!.width > 0 { deleteBackward(sender) }
            else if !extraRanges.isEmpty { applyCarets(MultiCursor.type("", ranges: allRanges.filter { $0.length > 0 }), actionName: L("Вырезать", "Cut")) }
            return
        }
        let sel = selectedRange()
        if isInTableCell {
            guard sel.length > 0 else { return }
            copy(sender)
            changeCell(sel, to: "", actionName: L("Вырезать", "Cut"))
            return
        }
        guard sel.length > 0, isEditable, !hasMarkedText() else { super.cut(sender); return }
        copy(sender)
        apply([TextEdit(sel, "")], selection: [NSRange(location: sel.location, length: 0)], actionName: L("Вырезать", "Cut"))
    }

    override func paste(_ sender: Any?) { pastePlain(sender) }

    override func pasteAsPlainText(_ sender: Any?) { pastePlain(sender) }

    override func pasteAsRichText(_ sender: Any?) { pastePlain(sender) }

    private func pastePlain(_ sender: Any?) {
        let pb = pasteboard
        guard let clip = string(from: pb) else { return }
        finishComposition()
        if isInTableCell {
            changeCell(selectedRange(), to: clip, actionName: L("Вставка", "Paste", context: "undo"))
            return
        }
        if let b = block {
            applyBlock(blockEditor.paste(clip, into: b), actionName: L("Вставка", "Paste", context: "undo"))
            return
        }
        if !extraRanges.isEmpty {
            let ranges = MultiCursor.normalize(allRanges)
            var pieces = TextCodec.lines(of: clip)
            if pieces.count > 1, pieces.last == "" { pieces.removeLast() }
            if pieces.count == ranges.count {
                // One line per caret.
                var edits: [TextEdit] = []
                var carets: [Int] = []
                var shift = 0
                for (r, p) in zip(ranges, pieces) {
                    edits.append(TextEdit(r, p))
                    let n = (p as NSString).length
                    carets.append(r.location + shift + n)
                    shift += n - r.length
                }
                applyCarets((edits, carets), actionName: L("Вставка", "Paste", context: "undo"))
            } else {
                applyCarets(MultiCursor.type(clip, ranges: ranges), actionName: L("Вставка", "Paste", context: "undo"))
            }
            return
        }
        // Text copied from a block goes back in as a block at the caret.
        if pb.types?.contains(.znotesBlock) == true, TextCodec.hasLineBreak(clip), selectedRange().length == 0 {
            let lc = lineColumn(of: selectedRange().location)
            let b = BlockSelection(lines: lc.line...lc.line, column: lc.column)
            applyBlock(blockEditor.paste(clip, into: b), actionName: L("Вставка", "Paste", context: "undo"))
            collapseMultiSelection()
            return
        }
        keepingBreaks { insertText(clip, replacementRange: selectedRange()) }
    }

    override func selectAll(_ sender: Any?) {
        if let cell = tableCell { setSelectedRange(cell.shown); return }
        collapseMultiSelection()
        super.selectAll(sender)
    }

    // MARK: Line commands

    /// With `list`, the numbers and the nesting of the lists around are kept, too.
    private func applyLineOp(_ r: LineOperations.Result?, _ name: String, list: ListLineCommand? = nil) {
        guard let r else { NSSound.beep(); return }
        if let list, performInList(list, actionName: name) { return }
        collapseMultiSelection()
        apply([r.edit], selection: [r.selection], actionName: name)
    }

    // MARK: Whole lines
    //
    // The system finds the ends of a line by paragraphs, and a line in pieces is several of them. These commands
    // (⌃A, ⌃E, ⌃K, ⌥↑, ⌥↓ and a triple click) work on the real line then; other lines keep the system behavior.

    /// The line at `location`, without its line break, if TextKit has it in pieces; nil for other lines.
    private func lineInPieces(at location: Int) -> NSRange? {
        let r = lineIndex.contentRange(ofLine: lineIndex.line(at: min(max(0, location), text.length)))
        return isInPieces(r) ? r : nil
    }

    /// Moves the caret, or with `extend` the end of the selection that is not anchored.
    private func moveCaret(to location: Int, extend: Bool) {
        let sel = selectedRange()
        guard extend else {
            setSelectedRange(NSRange(location: location, length: 0))
            scrollRangeToVisible(selectedRange())
            return
        }
        let anchor = location <= sel.location ? NSMaxRange(sel) : sel.location
        setSelectedRange(NSRange(location: min(anchor, location), length: abs(anchor - location)),
                         affinity: location < anchor ? .upstream : .downstream, stillSelecting: false)
        scrollRangeToVisible(NSRange(location: location, length: 0))
    }

    private func moveToLineStart(extend: Bool) -> Bool {
        guard let line = lineInPieces(at: selectedRange().location) else { return false }
        moveCaret(to: line.location, extend: extend)
        return true
    }

    private func moveToLineEnd(extend: Bool) -> Bool {
        guard let line = lineInPieces(at: NSMaxRange(selectedRange())) else { return false }
        moveCaret(to: NSMaxRange(line), extend: extend)
        return true
    }

    /// ⌥⇧↓ and ⌥⇧↑: to the end (start) of the line, and from there to the end (start) of the next (previous) one.
    /// False when no line in pieces is involved.
    private func extendByLine(forward: Bool) -> Bool {
        let sel = selectedRange(), from = forward ? NSMaxRange(sel) : sel.location
        var line = lineIndex.line(at: from)
        if forward, from == NSMaxRange(lineIndex.contentRange(ofLine: line)), line + 1 < lineIndex.lineCount { line += 1 }
        if !forward, from == lineIndex.start(ofLine: line), line > 0 { line -= 1 }
        let target = lineIndex.contentRange(ofLine: line)
        // Also when the other end is in one: the system would continue from its paragraph.
        guard isInPieces(target) || lineInPieces(at: sel.location) != nil || lineInPieces(at: NSMaxRange(sel)) != nil else { return false }
        moveCaret(to: forward ? NSMaxRange(target) : target.location, extend: true)
        return true
    }

    override func moveToBeginningOfParagraph(_ sender: Any?) {
        if !moveToLineStart(extend: false) { super.moveToBeginningOfParagraph(sender) }
    }

    override func moveToEndOfParagraph(_ sender: Any?) {
        if !moveToLineEnd(extend: false) { super.moveToEndOfParagraph(sender) }
    }

    override func moveToBeginningOfParagraphAndModifySelection(_ sender: Any?) {
        if !moveToLineStart(extend: true) { super.moveToBeginningOfParagraphAndModifySelection(sender) }
    }

    override func moveToEndOfParagraphAndModifySelection(_ sender: Any?) {
        if !moveToLineEnd(extend: true) { super.moveToEndOfParagraphAndModifySelection(sender) }
    }

    override func moveParagraphBackwardAndModifySelection(_ sender: Any?) {
        if !extendByLine(forward: false) { super.moveParagraphBackwardAndModifySelection(sender) }
    }

    override func moveParagraphForwardAndModifySelection(_ sender: Any?) {
        if !extendByLine(forward: true) { super.moveParagraphForwardAndModifySelection(sender) }
    }

    override func deleteToEndOfParagraph(_ sender: Any?) {
        let sel = selectedRange()
        guard !hasMultiSelection, !hasMarkedText(), sel.length == 0, let line = lineInPieces(at: sel.location),
              sel.location < NSMaxRange(line) else { super.deleteToEndOfParagraph(sender); return }
        // The system command deletes a selection as it is and keeps the text for ⌃Y.
        setSelectedRange(NSRange(location: sel.location, length: NSMaxRange(line) - sel.location))
        super.deleteToEndOfParagraph(sender)
    }

    override func deleteToBeginningOfParagraph(_ sender: Any?) {
        let sel = selectedRange()
        guard !hasMultiSelection, !hasMarkedText(), sel.length == 0, let line = lineInPieces(at: sel.location),
              sel.location > line.location else { super.deleteToBeginningOfParagraph(sender); return }
        setSelectedRange(NSRange(location: line.location, length: sel.location - line.location))
        super.deleteToBeginningOfParagraph(sender)
    }

    /// The ranges of a triple click (and of dragging after it) with the lines in pieces in them taken as a whole.
    private func wholeLinesInPieces(_ ranges: [NSValue]) -> [NSValue] {
        ranges.map { value in
            var r = value.rangeValue
            guard r.length > 0 else { return value }
            for loc in [r.location, NSMaxRange(r) - 1] where lineInPieces(at: loc) != nil {
                // With the line break, as the system does.
                let line = lineIndex.line(at: loc), start = lineIndex.start(ofLine: line)
                let end = line + 1 < lineIndex.lineCount ? lineIndex.start(ofLine: line + 1) : text.length
                r = NSUnionRange(r, NSRange(location: start, length: end - start))
            }
            return NSValue(range: r)
        }
    }

    @objc func duplicateLine(_ sender: Any?) {
        if isRefusedInCell(#selector(duplicateLine(_:))) { return }
        let sel = selectedRange()
        if isInTableCell {
            changeCell(NSRange(location: NSMaxRange(sel), length: 0), to: text.substring(with: sel), actionName: L("Дублировать", "Duplicate"), selects: true)
            return
        }
        // With a selection inside one line, duplicate just the selection (like Notepad++).
        if sel.length > 0, NSMaxRange(sel) <= lineIndex.contentEnd(ofLine: lineIndex.line(at: sel.location)) {
            let s = text.substring(with: sel)
            apply([TextEdit(NSRange(location: NSMaxRange(sel), length: 0), s)],
                  selection: [NSRange(location: NSMaxRange(sel), length: sel.length)], actionName: L("Дублировать", "Duplicate"))
            return
        }
        applyLineOp(lineOps.duplicate(sel), L("Дублировать строку", "Duplicate Line"))
    }

    @objc func deleteLine(_ sender: Any?) {
        if isRefusedInCell(#selector(deleteLine(_:))) { return }
        if isInTableCell { deleteTableRow(); return }
        applyLineOp(lineOps.delete(selectedRange()), L("Удалить строку", "Delete Line"), list: .delete)
    }
    @objc func moveLineUp(_ sender: Any?) {
        if isRefusedInCell(#selector(moveLineUp(_:))) { return }
        applyLineOp(lineOps.moveUp(selectedRange()), L("Переместить строку", "Move Line"), list: .moveUp)
    }
    @objc func moveLineDown(_ sender: Any?) {
        if isRefusedInCell(#selector(moveLineDown(_:))) { return }
        applyLineOp(lineOps.moveDown(selectedRange()), L("Переместить строку", "Move Line"), list: .moveDown)
    }

    @objc func indentLines(_ sender: Any?) {
        if isRefusedInCell(#selector(indentLines(_:))) { return }
        applyLineOp(lineOps.indent(selectedRange(), unit: options.indent.unit), L("Отступ", "Indent", context: "undo"),
                    list: .indent(unit: options.indent.unit))
    }

    @objc func outdentLines(_ sender: Any?) {
        if isRefusedInCell(#selector(outdentLines(_:))) { return }
        let width = options.indent.levelWidth(tabWidth: options.tabWidth)
        let r = lineOps.outdent(selectedRange(), tabWidth: width)
        if r.edit.replacement == text.substring(with: r.edit.range) { return }
        applyLineOp(r, L("Отступ", "Outdent", context: "undo"), list: .outdent(tabWidth: width))
    }

    private func changeCase(_ mode: CaseChange) {
        if isRefusedInCell(#selector(makeUpperCase(_:))) { return }
        if isInTableCell {
            if let edit = lineOps.changeCase(selectedRange(), to: mode)?.edit { changeCell(edit.range, to: edit.replacement, actionName: L("Регистр", "Change Case"), selects: true) }
            return
        }
        if block != nil || !extraRanges.isEmpty {
            // Every part of a multi-selection.
            let ranges = block.map { blockEditor.segments($0).map(\.range) } ?? MultiCursor.normalize(allRanges)
            let edits = ranges.compactMap { lineOps.changeCase($0, to: mode)?.edit }.filter { $0.range.length > 0 }
            let keep = block
            apply(edits, actionName: L("Регистр", "Change Case"))
            if let keep { setBlock(keep) }
            return
        }
        applyLineOp(lineOps.changeCase(selectedRange(), to: mode), L("Регистр", "Change Case"))
    }

    @objc func makeUpperCase(_ sender: Any?) { changeCase(.upper) }
    @objc func makeLowerCase(_ sender: Any?) { changeCase(.lower) }
    @objc func makeTitleCase(_ sender: Any?) { changeCase(.title) }
    @objc func invertCase(_ sender: Any?) { changeCase(.invert) }

    // MARK: Geometry

    /// Caret rectangle at a character location, in view coordinates. For segments that are not `.selection` TextKit forgets
    /// that the rows of a list item start further than its first one.
    func caretRect(at location: Int) -> NSRect? {
        if let inTable = decorations?.caretRectInTable(at: location) { return inTable }
        guard let tlm = textLayoutManager, let tcm = tlm.textContentManager,
              let loc = tcm.location(tcm.documentRange.location, offsetBy: location) else { return nil }
        var rect: NSRect?
        tlm.enumerateTextSegments(in: NSTextRange(location: loc), type: .selection, options: [.rangeNotRequired]) { _, frame, _, _ in
            rect = frame
            return false
        }
        guard var r = rect else { return nil }
        r.origin.x += textContainerOrigin.x
        r.origin.y += textContainerOrigin.y
        return r
    }

    /// x of visual column `col` on `line` (virtual columns extend past the line end), and the line's rect.
    private func columnRect(line: Int, column: Int) -> NSRect? {
        let r = lineIndex.contentRange(ofLine: line)
        let p = columns.location(forColumn: column, lineStart: r.location, lineEnd: NSMaxRange(r), in: text)
        guard var rect = caretRect(at: p.location) else { return nil }
        // Past the line end (virtual spaces) or inside a tab: offset by the missing columns.
        let actual = columns.column(of: p.location, lineStart: r.location, in: text)
        rect.origin.x += CGFloat(column - actual) * spaceWidth
        return rect
    }

    // MARK: Drawing

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        decorations?.drawBlocks(in: rect)
        if options.highlightCurrentLine, !hasMultiSelection, selectedRange().length == 0, !isInTableCell,
           let caret = caretRect(at: selectedRange().location) {
            let line = NSRect(x: rect.minX, y: caret.minY, width: rect.width, height: max(caret.height, 1))
            if line.intersects(rect) {
                NSColor.controlAccentColor.withAlphaComponent(0.07).setFill()
                line.fill()
            }
        }
        if numbersWidth > 0 { numbers?.drawInText(rect) }
        drawMultiSelection(in: rect)
        drawHalfBreaks()
        drawErrorMark(in: rect)
    }

    private func drawHalfBreaks() {
        for half in halfBreaks {
            guard var mark = caretRect(at: half.location) else { continue }
            // Inside the edge when the line fills the whole width.
            mark.origin.x = min(mark.minX, visibleRect.maxX - spaceWidth)
            mark.size.width = spaceWidth
            (window?.isKeyWindow == true && window?.firstResponder === self ? selectionColor
                                                                            : .unemphasizedSelectedTextBackgroundColor).setFill()
            mark.fill()
        }
    }

    /// Under the character at `errorMark`; at the end of a line or of the text, under the place of one.
    var errorMarkRect: NSRect? {
        guard let location = errorMark, location <= text.length, let start = caretRect(at: location) else { return nil }
        var width = spaceWidth
        if location < text.length, let end = caretRect(at: NSMaxRange(text.rangeOfComposedCharacterSequence(at: location))),
           end.minY == start.minY, end.minX > start.minX { width = end.minX - start.minX }
        return NSRect(x: start.minX, y: start.maxY - 2, width: width, height: 2)
    }

    private func drawErrorMark(in dirty: NSRect) {
        guard let mark = errorMarkRect, mark.intersects(dirty) else { return }
        NSColor.systemRed.setFill()
        mark.fill()
    }

    private func drawMultiSelection(in dirty: NSRect) {
        let visible = visibleRect.union(dirty)
        if let b = block {
            let color = multiSelectionColor
            for line in b.lines where line < lineIndex.lineCount {
                guard let a = columnRect(line: line, column: b.startColumn) else { continue }
                if a.maxY < visible.minY { continue }
                if a.minY > visible.maxY { break }
                if b.width > 0, let e = columnRect(line: line, column: b.endColumn) {
                    color.setFill()
                    NSRect(x: a.minX, y: a.minY, width: max(1, e.minX - a.minX), height: a.height).fill()
                }
                // A caret on every row.
                insertionPointColor.setFill()
                let x = b.headColumn == b.startColumn ? a.minX : (columnRect(line: line, column: b.headColumn)?.minX ?? a.minX)
                NSRect(x: x, y: a.minY, width: 1.5, height: a.height).fill()
            }
        }
        for r in extraRanges {
            if r.length > 0 {
                multiSelectionColor.setFill()
                guard let tlm = textLayoutManager, let tcm = tlm.textContentManager,
                      let s = tcm.location(tcm.documentRange.location, offsetBy: r.location),
                      let e = tcm.location(s, offsetBy: r.length), let tr = NSTextRange(location: s, end: e) else { continue }
                tlm.enumerateTextSegments(in: tr, type: .selection, options: []) { _, frame, _, _ in
                    frame.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y).fill()
                    return true
                }
            }
            if let c = caretRect(at: NSMaxRange(r)), c.intersects(visible) {
                insertionPointColor.setFill()
                NSRect(x: c.minX, y: c.minY, width: 1.5, height: c.height).fill()
            }
        }
    }

    override func setNeedsDisplay(_ invalidRect: NSRect, avoidAdditionalLayout flag: Bool) {
        // The current-line band spans the full width; redraw whole lines when the caret moves.
        var r = invalidRect
        if options.highlightCurrentLine { r = NSRect(x: 0, y: invalidRect.minY, width: bounds.width, height: invalidRect.height) }
        super.setNeedsDisplay(r, avoidAdditionalLayout: flag)
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let allowed = allowsInCell(item.action) { return allowed }
        switch item.action {
        case #selector(moveLineUp(_:)), #selector(moveLineDown(_:)), #selector(duplicateLine(_:)), #selector(deleteLine(_:)),
             #selector(indentLines(_:)), #selector(outdentLines(_:)), #selector(makeUpperCase(_:)), #selector(makeLowerCase(_:)),
             #selector(makeTitleCase(_:)), #selector(invertCase(_:)), #selector(formatJSON(_:)), #selector(compactJSON(_:)):
            return isEditable
        case #selector(paste(_:)), #selector(pasteAsPlainText(_:)):
            // Only the type is checked: reading the contents in the background can trigger the system's paste prompt.
            return isEditable && pasteboard.availableType(from: [.string]) != nil
        case #selector(copy(_:)), #selector(cut(_:)):
            if hasMultiSelection { return true }
            if let selected = selectionInCell { return selected.length > 0 && (isEditable || item.action == #selector(copy(_:))) }
            return super.validateMenuItem(item)
        default:
            return super.validateMenuItem(item)
        }
    }
}
