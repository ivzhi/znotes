import AppKit
import ZNotesCore

/// The cell with the cursor. It shows the source of the cell and changes nothing by itself: every edit goes to the main
/// text view, and the text comes back from the document. Only what an input method has not finished is here and nowhere else.
final class TableCellEditor: NSTextView {
    private weak var owner: ZTextView?
    /// Where the text of the cell is in the document.
    private(set) var place = NSRange(location: 0, length: 0)
    private var isSyncing = false
    private var composingCalls = 0
    /// An input method composes: where its text starts and how much text of the cell follows it.
    private var composition: (start: Int, tail: Int)?

    init(owner: ZTextView) {
        self.owner = owner
        // TextKit 1, as `TableGridView` measures.
        let storage = NSTextStorage(), manager = CellLayoutManager(), container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        super.init(frame: .zero, textContainer: container)
        ownedStorage = storage
        isRichText = false
        importsGraphics = false
        usesRuler = false
        usesFontPanel = false
        allowsUndo = false
        usesFindBar = false
        drawsBackground = false
        isVerticallyResizable = false
        isHorizontallyResizable = false
        textContainerInset = .zero
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        smartInsertDeleteEnabled = false
    }

    /// Of the text of the table: the rows are laid out by it.
    var cellFont: NSFont? {
        didSet { if let cellFont { (layoutManager as? CellLayoutManager)?.font = cellFont } }
    }

    /// With TextKit 1 nobody else keeps it.
    private var ownedStorage: NSTextStorage?

    required init?(coder: NSCoder) { fatalError() }

    override init(frame: NSRect, textContainer: NSTextContainer?) { super.init(frame: frame, textContainer: textContainer) }

    /// ⌘Z in a cell is that of the document.
    override var undoManager: UndoManager? { owner?.undoManager }

    // MARK: From the document

    var isComposing: Bool { composition != nil }

    /// Not while an input method composes.
    func show(_ text: NSAttributedString, at place: NSRange, selection: NSRange, typing: [NSAttributedString.Key: Any]) {
        guard !isComposing else { return }
        isSyncing = true
        defer { isSyncing = false }
        self.place = place
        if !attributedString().isEqual(to: text) { textStorage?.setAttributedString(text) }
        typingAttributes = typing
        let own = NSRange(location: selection.location - place.location, length: selection.length)
        if selectedRange() != own, own.location >= 0, NSMaxRange(own) <= text.length { super.setSelectedRanges([NSValue(range: own)], affinity: selectionAffinity, stillSelecting: false) }
    }

    // MARK: To the document

    private func inDocument(_ r: NSRange) -> NSRange { NSRange(location: place.location + r.location, length: r.length) }

    override func shouldChangeText(in range: NSRange, replacementString s: String?) -> Bool {
        if isSyncing || composingCalls > 0 { return true }
        if let s { owner?.changeCell(inDocument(range), to: s) }
        return false
    }

    override func shouldChangeText(inRanges ranges: [NSValue], replacementStrings: [String]?) -> Bool {
        if isSyncing || composingCalls > 0 { return true }
        if ranges.count == 1, let s = replacementStrings?.first { owner?.changeCell(inDocument(ranges[0].rangeValue), to: s) }
        return false
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if isComposing { composing { super.insertText(string, replacementRange: replacementRange) }; return }
        let s = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if replacementRange.location == NSNotFound, owner?.surroundSelection(typing: s) == true { return }
        owner?.changeCell(inDocument(replacementRange.location == NSNotFound ? selectedRange() : replacementRange), to: s)
    }

    override func setMarkedText(_ string: Any, selectedRange selection: NSRange, replacementRange: NSRange) {
        if let c = composition, replacementRange.location != NSNotFound,
           replacementRange.location < c.start || NSMaxRange(replacementRange) > (textStorage?.length ?? 0) - c.tail { finishComposition() }
        if composition == nil {
            let r = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
            composition = (r.location, (textStorage?.length ?? 0) - NSMaxRange(r))
        }
        composing { super.setMarkedText(string, selectedRange: selection, replacementRange: replacementRange) }
    }

    override func unmarkText() { composing { super.unmarkText() } }

    private func composing(_ call: () -> Void) {
        composingCalls += 1
        call()
        composingCalls -= 1
        guard composingCalls == 0, let c = composition else { return }
        guard !hasMarkedText() else { owner?.decorations?.compositionChanged(); return }
        composition = nil
        let length = textStorage?.length ?? 0
        let new = (string as NSString).substring(with: NSRange(location: c.start, length: max(0, length - c.tail - c.start)))
        let old = NSRange(location: place.location + c.start, length: place.length - c.tail - c.start)
        if old.length > 0 || !new.isEmpty { owner?.changeCell(old, to: new) }
        owner?.decorations?.compositionChanged()
    }

    /// Accepts the unfinished text as it is. The one way out of a composition before anything else happens.
    func finishComposition() {
        guard isComposing else { return }
        inputContext?.discardMarkedText()
        unmarkText()
    }

    // MARK: Selection

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        guard !isSyncing, composingCalls == 0, let r = ranges.first?.rangeValue else {
            super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
            return
        }
        // A click away from the unfinished text.
        finishComposition()
        let length = textStorage?.length ?? 0, old = selectedRange()
        let start = outsidePair(min(r.location, length), from: old.location), end = r.length == 0 ? start : outsidePair(min(NSMaxRange(r), length), from: NSMaxRange(old))
        let new = NSRange(location: min(start, end), length: abs(end - start))
        super.setSelectedRanges([NSValue(range: new)], affinity: affinity, stillSelecting: stillSelecting)
        owner?.selectInCell(inDocument(new))
    }

    /// `\|` is one character.
    private func outsidePair(_ at: Int, from old: Int) -> Int {
        guard CellText.isInsidePair(at, in: string as NSString) else { return at }
        return old < at ? at + 1 : at - 1
    }

    // MARK: Keys

    override func doCommand(by selector: Selector) {
        if isComposing { super.doCommand(by: selector) } else { owner?.doCommand(by: selector) }
    }

    /// What a key does inside of the text of the cell.
    func perform(_ selector: Selector) { super.doCommand(by: selector) }

    /// ↑ and ↓ stay in the cell while there is a line above or below.
    func hasLine(above: Bool) -> Bool {
        guard let manager = layoutManager, let container = textContainer, let length = textStorage?.length, length > 0 else { return false }
        manager.ensureLayout(for: container)
        let at = above ? selectedRange().location : NSMaxRange(selectedRange())
        let caret = manager.lineFragmentRect(forGlyphAt: manager.glyphIndexForCharacter(at: min(at, length - 1)), effectiveRange: nil)
        let edge = manager.lineFragmentRect(forGlyphAt: above ? 0 : manager.numberOfGlyphs - 1, effectiveRange: nil)
        // The caret after the last letter of a wrapped line is drawn at the start of the next one.
        return above ? caret.minY > edge.minY + 0.5 : caret.minY < edge.minY - 0.5
    }

    /// Of the character at `location` of the document, in the coordinates of the editor.
    func caretRect(at location: Int) -> NSRect {
        guard let manager = layoutManager, let container = textContainer, let length = textStorage?.length else { return bounds }
        manager.ensureLayout(for: container)
        let i = min(max(0, location - place.location), length), height = (manager as? CellLayoutManager)?.lineHeight ?? 0
        guard length > 0 else {
            let x: CGFloat = switch (typingAttributes[.paragraphStyle] as? NSParagraphStyle)?.alignment { case .center: bounds.midX; case .right: bounds.maxX; default: 0 }
            return NSRect(x: x, y: 0, width: 0, height: height)
        }
        let glyph = manager.glyphIndexForCharacter(at: min(i, length - 1))
        let r = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        return NSRect(x: i == length ? r.maxX : r.minX, y: r.minY, width: 0, height: r.height)
    }

    /// The place in the document nearest to a point of the editor.
    func location(at p: NSPoint) -> Int { place.location + min(characterIndexForInsertion(at: p), place.length) }

    // MARK: Focus

    override func resignFirstResponder() -> Bool {
        finishComposition()
        if let owner { MainActor.assumeIsolated { CompletionController.shared.close(for: owner) } }
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow window: NSWindow?) {
        finishComposition()
        super.viewWillMove(toWindow: window)
    }

    override func mouseDown(with event: NSEvent) {
        // From the grid the click came through `EditorDecorations.press` already.
        if let grid = superview as? TableGridView, !isPressed { grid.mouseDown(with: event) } else { super.mouseDown(with: event) }
    }

    private var isPressed = false

    func track(_ event: NSEvent) {
        isPressed = true
        defer { isPressed = false }
        super.mouseDown(with: event)
    }

    // MARK: Commands
    //
    // The commands NSTextView does not have go on along the responder chain, to the main text view.

    override func copy(_ sender: Any?) { owner?.copy(sender) }
    override func cut(_ sender: Any?) { owner?.cut(sender) }
    override func paste(_ sender: Any?) { owner?.paste(sender) }
    override func pasteAsPlainText(_ sender: Any?) { owner?.paste(sender) }
    override func pasteAsRichText(_ sender: Any?) { owner?.paste(sender) }
    override func complete(_ sender: Any?) { owner?.complete(sender) }
    override func selectAll(_ sender: Any?) {
        finishComposition()
        super.selectAll(sender)
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)), #selector(cut(_:)), #selector(paste(_:)), #selector(pasteAsPlainText(_:)): return owner?.validateMenuItem(item) ?? false
        default: return super.validateMenuItem(item)
        }
    }

    // Files dropped on a cell open as tabs, and other text has no place here: the main view decides.
    override func updateDragTypeRegistration() { unregisterDraggedTypes() }

    override func accessibilityLabel() -> String? {
        guard let grid = superview as? TableGridView, let cell = grid.active?.cell else { return nil }
        return TableGridView.name(row: cell / grid.grid.columns, column: cell % grid.grid.columns)
    }
}
