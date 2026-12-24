import AppKit
import CSoftText
import ZNotesCore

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
    /// Paragraphs TextKit has laid out for this editor (tests: an edit must not cost the whole text).
    private(set) var paragraphsLaidOut = 0
    private var suppressChanges = false
    /// Undo or redo has changed the characters, and the text view has not reported it yet.
    private var unreportedHistoryChange = false
    /// Font choice the text is currently laid out with (`Document.monospaced`).
    private var typographyMonospaced = true
    private(set) var settings: AppSettings
    private var highlighter: SyntaxHighlighter?
    /// Find-bar matches to highlight (set by the find bar; nil when it is closed).
    var searchHighlight: TextSearch? { didSet { invalidateHighlights() } }
    private var bracketPair: (Int, Int)?
    /// Shared with this editor's layout fragments: they draw invisibles only while it is on.
    private let invisiblesFlag = InvisiblesFlag()
    var invisiblesShown: Bool { invisiblesFlag.on }
    /// Indent in effect for this tab (see `Document.effectiveIndent`).
    private(set) var indent: IndentStyle = .spaces(4)
    var onSelectionChange: (() -> Void)?
    var onScroll: (() -> Void)?
    /// Every change of the characters: range before the edit and the inserted text (plugins' TEXT_CHANGED).
    var onTextEdited: ((NSRange, String) -> Void)?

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
        contentStorage.textStorage = ZSoftTextStorage() // divides very long lines for TextKit
        let layoutManager = NSTextLayoutManager()
        contentStorage.addTextLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 800, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.textContainer = container
        textView = ZTextView(frame: scrollView.contentView.bounds, textContainer: container)
        ruler = LineNumberRuler(scrollView: scrollView, orientation: .verticalRuler)
        super.init()
        layoutManager.delegate = self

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
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.drawsBackground = true
        textView.lineIndex = lineIndex
        textView.delegate = self
        textView.textStorage?.delegate = self

        NotificationCenter.default.addObserver(self, selector: #selector(storageEdited(_:)),
                                               name: NSTextStorage.didProcessEditingNotification, object: textView.textStorage)
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(historyChanged), name: name, object: document.undoManager)
        }
        applyColors()
        applyTypography()
        textView.string = text
        lineIndex.rebuild(textView.text)

        scrollView.documentView = textView
        ruler.clientView = textView
        ruler.lineIndex = lineIndex
        scrollView.verticalRulerView = ruler
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        textView.onMultiSelectionChange = { [weak self] in self?.onSelectionChange?() }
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

    func apply(settings s: AppSettings, initial: Bool = false) {
        let old = settings
        settings = s
        indent = document.effectiveIndent(settings: s, text: textView.text)
        textView.options = EditorOptions(tabWidth: s.tabWidth, indent: indent, language: indentLanguage(),
                                         highlightCurrentLine: s.highlightCurrentLine)
        invisiblesFlag.on = s.showInvisibles
        invisiblesFlag.lineEnding = document.lineEnding
        let recolored = old.colors != s.colors
        if recolored { applyColors() }
        if initial || recolored || old.showInvisibles != s.showInvisibles
            || old.fontName != s.fontName || old.textFontName != s.textFontName || old.fontSize != s.fontSize
            || old.tabWidth != s.tabWidth || typographyMonospaced != document.monospaced {
            applyTypography()
        }
        let previousMargin = textView.lineEndingMargin
        textView.lineEndingMargin = s.showInvisibles && !s.wrapLines ? invisiblesFlag.labelWidth : 0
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
        if initial || old.showLineNumbers != s.showLineNumbers {
            scrollView.hasVerticalRuler = s.showLineNumbers
            scrollView.rulersVisible = s.showLineNumbers
        }
        updateLanguage()
        if !initial, old.showInvisibles != s.showInvisibles { redrawFragments() }
        if !initial { invalidateHighlights() }
        textView.needsDisplay = true
    }

    /// Language by file extension; tells the indent rules whether brackets open a block.
    private func indentLanguage() -> SyntaxLanguage? {
        SyntaxLanguage.forExtension(document.fileURL?.pathExtension ?? "")
    }

    /// Re-reads the indent of the tab (after a menu choice or a reload) and tells the text view.
    func refreshIndent() { apply(settings: settings) }

    /// The tab switched between the two fonts.
    func fontChoiceChanged() { apply(settings: settings) }

    func setFontSize(_ size: CGFloat) {
        var s = settings
        s.fontSize = Double(size)
        apply(settings: s)
    }

    /// Text color of the current settings; follows the light/dark appearance by itself.
    private var textColor = NSColor.textColor

    /// The text itself is recolored by `applyTypography`.
    private func applyColors() {
        let background = Theme.editorBackground(settings.colors)
        textColor = Theme.editorText(settings.colors)
        textView.textColor = textColor
        textView.backgroundColor = background
        scrollView.backgroundColor = background
        ruler.background = background
    }

    private func applyTypography() {
        typographyMonospaced = document.monospaced
        let font = Self.font(settings, monospaced: typographyMonospaced)
        let para = NSMutableParagraphStyle()
        let space = (" " as NSString).size(withAttributes: [.font: font]).width
        // Keep the wrap position stable when switching between LF, CR and CRLF.
        if invisiblesFlag.on {
            invisiblesFlag.configure(for: font)
            para.tailIndent = -invisiblesFlag.labelWidth
        }
        para.tabStops = []
        para.defaultTabInterval = CGFloat(max(1, settings.tabWidth)) * space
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
        textView.forgetWidth()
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

    /// The first characters of the lines, right of the line numbers. AppKit does not always put the text view at x = 0:
    /// in the editor shown at the first launch it starts under the numbers, at minus their width.
    private func scrollToLineStart() {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: textView.frame.minX - clip.contentInsets.left, y: clip.bounds.minY))
        scrollView.reflectScrolledClipView(clip)
    }

    func lineEndingChanged() {
        invisiblesFlag.lineEnding = document.lineEnding
        if invisiblesFlag.on { redrawFragments() }
    }

    /// Fragments draw into cached layers; invalidating their layout makes the visible ones draw again.
    private func redrawFragments() {
        guard let tlm = textView.textLayoutManager else { return }
        if let r = visibleCharacterRange(margin: 0), let tr = textRange(r) { tlm.invalidateLayout(for: tr) }
        else { tlm.invalidateLayout(for: tlm.documentRange) }
        tlm.textViewportLayoutController.layoutViewport()
        textView.updateViewportWidth()
        textView.needsDisplay = true
    }

    private func relayout() {
        guard let tlm = textView.textLayoutManager else { return }
        tlm.invalidateLayout(for: tlm.documentRange)
        textView.needsLayout = true
        textView.needsDisplay = true
    }

    func updateLanguage() {
        let ext = document.fileURL?.pathExtension ?? ""
        highlighter = settings.syntaxHighlighting ? SyntaxLanguage.forExtension(ext).map(SyntaxHighlighter.init) : nil
    }

    /// Replaces the whole text without marking the document dirty (reload from disk).
    func replaceAllText(_ text: String) {
        suppressChanges = true
        textView.collapseMultiSelection()
        textView.string = text
        document.undoManager.removeAllActions()
        suppressChanges = false
    }

    /// Restores selection and scroll position from the session once the view is in a window.
    func restoreViewState() {
        // At launch the views have no size yet, and heights depend on the width.
        textView.window?.layoutIfNeeded()
        let len = textView.text.length
        let sel = document.restoredSelection
        let loc = min(max(0, sel.location), len)
        let selLen = min(max(0, sel.length), len - loc)
        textView.setSelectedRange(NSRange(location: loc, length: selLen))
        guard document.restoredScrollY > 0 else {
            textView.scrollRangeToVisible(textView.selectedRange())
            restoredY = scrollView.contentView.bounds.minY
            return
        }
        scrollToLineStart()
        applyRestoredScroll()
    }

    /// Scrolls to the vertical position saved in the session. After a jump to the middle of a file (⌘L, search, the
    /// scroller) that position is TextKit's estimate: the exact height of the text above is not known. In a text of up
    /// to 2 million characters the same estimates put it at the same line again. A larger one is laid out down to
    /// that place, but not longer than `restoreLayoutLimit`. When the caret should be on the screen, it decides.
    func applyRestoredScroll() {
        let clip = scrollView.contentView, y = document.restoredScrollY
        let caret = textView.selectedRange().location
        let estimate = textView.caretRect(at: caret)
        restores += 1
        // Estimates differ between launches: in a big text the same height may be thousands of lines away. With a very
        // long line they differ by several percent, and the caret is the better guess even if it was not that near.
        let isEstimate = textView.text.length >= 2_000_000 && !layoutText(downTo: y + clip.bounds.height)
        let hasLongLine = (textView.textStorage as? ZSoftTextStorage)?.boundaries.isEmpty == false
        let error = y * (isEstimate && hasLongLine ? 0.15 : 0.005)
        textView.sizeToFit()
        scroll(toY: y)
        textView.textLayoutManager?.textViewportLayoutController.layoutViewport()
        restoredY = clip.bounds.minY
        if let estimate, estimate.maxY > y - error, estimate.minY < y + clip.bounds.height + error {
            showRestoredCaret(at: caret, checks: 4)
        }
    }

    /// TextKit corrects its estimates while the window is being drawn, so the check is repeated a few times unless
    /// the user has scrolled or moved the caret.
    private func showRestoredCaret(at caret: Int, checks: Int) {
        guard let controller = textView.textLayoutManager?.textViewportLayoutController else { return }
        let clip = scrollView.contentView
        for _ in 0..<8 {
            controller.layoutViewport()
            if let r = visibleCharacterRange(margin: 0), NSLocationInRange(caret, r) { break }
            guard let rect = textView.caretRect(at: caret) else { break }
            scroll(toY: max(0, rect.midY - clip.bounds.height / 2))
        }
        let y = clip.bounds.minY, version = document.contentVersion, restore = restores
        restoredY = y
        guard checks > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak document] in
            // The tab may be closed by then; `self.document` does not keep it alive.
            guard let self, let document, document.contentVersion == version,
                  self.textView.selectedRange().location == caret, self.restores == restore, self.isAtRestoredScroll else { return }
            self.showRestoredCaret(at: caret, checks: checks - 1)
        }
    }

    /// Where the restored position put the text; nil in a tab without one.
    private var restoredY: CGFloat?
    private var restores = 0
    /// The user has not scrolled since the position was restored.
    var isAtRestoredScroll: Bool { restoredY.map { abs(scrollView.contentView.bounds.minY - $0) < 0.5 } ?? false }

    private static let restoreLayoutLimit: TimeInterval = 0.2

    /// Lays the text out from the start to `y`, or as far as the time allows. False when it did not get there.
    private func layoutText(downTo y: CGFloat) -> Bool {
        guard let tlm = textView.textLayoutManager else { return false }
        var reached = true
        let deadline = Date().addingTimeInterval(Self.restoreLayoutLimit)
        let bottom = y - textView.textContainerOrigin.y
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { fragment in
            guard fragment.layoutFragmentFrame.maxY < bottom else { return false }
            reached = Date() < deadline
            return reached
        }
        return reached
    }

    private func scroll(toY y: CGFloat) {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: Text changes

    @objc private func storageEdited(_ n: Notification) {
        guard let storage = n.object as? ZSoftTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
        let r = storage.editedCharacterRange
        lineIndex.update(textView.text, editedRange: r, changeInLength: storage.changeInLength)
        if let onTextEdited {
            let old = NSRange(location: r.location, length: max(0, r.length - storage.changeInLength))
            onTextEdited(old, textView.text.substring(with: r))
        }
        ruler.textDidChange()
        textView.contentWidthChanged()
        if document.undoManager.isUndoing || document.undoManager.isRedoing { unreportedHistoryChange = true }
    }

    /// With TextKit 2, NSTextView changes the text on undo and redo but does not call `didChangeText`. Without it the
    /// tab is not marked as changed and the session keeps the text from before the undo.
    @objc private func historyChanged() {
        if unreportedHistoryChange { textView.didChangeText() }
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
        invalidateHighlights()
        guard !suppressChanges else { return }
        document.textDidChange()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        updateBracketHighlight()
        ruler.needsDisplay = true
        onSelectionChange?()
    }

    @objc private func boundsChanged() {
        ruler.needsDisplay = true
        invalidateHighlights()
        onScroll?()
    }

    // MARK: Highlighting
    //
    // Syntax colors, find matches and the bracket pair are TextKit 2 rendering attributes (they do not touch the
    // text storage or undo). Only the visible part of the text (plus a margin) is processed, once per runloop
    // turn after a scroll, edit or selection change, so the cost does not depend on the file size.

    private var highlightScheduled = false
    /// Range that currently carries our rendering attributes.
    private var highlightedRange: NSRange?

    func invalidateHighlights() {
        guard !highlightScheduled else { return }
        highlightScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.highlightScheduled = false
            self?.highlightVisibleText()
        }
    }

    /// Characters currently on screen, extended by a margin.
    func visibleCharacterRange(margin: Int = 3000) -> NSRange? {
        guard let tlm = textView.textLayoutManager, let tcm = tlm.textContentManager else { return nil }
        let rect = textView.visibleRect
        let origin = textView.textContainerOrigin
        let top = tlm.textLayoutFragment(for: NSPoint(x: 0, y: max(0, rect.minY - origin.y)))
        let bottom = tlm.textLayoutFragment(for: NSPoint(x: 0, y: rect.maxY - origin.y))
        let vp = tlm.textViewportLayoutController.viewportRange
        guard let startLoc = top?.rangeInElement.location ?? vp?.location else { return nil }
        let endLoc = bottom?.rangeInElement.endLocation ?? vp?.endLocation ?? tcm.documentRange.endLocation
        let length = textView.text.length
        let a = max(0, tcm.offset(from: tcm.documentRange.location, to: startLoc) - margin)
        let b = min(length, tcm.offset(from: tcm.documentRange.location, to: endLoc) + margin)
        return b >= a ? NSRange(location: a, length: b - a) : nil
    }

    private func textRange(_ r: NSRange) -> NSTextRange? {
        guard let tcm = textView.textLayoutManager?.textContentManager,
              let s = tcm.location(tcm.documentRange.location, offsetBy: r.location),
              let e = tcm.location(s, offsetBy: r.length) else { return nil }
        return NSTextRange(location: s, end: e)
    }

    private func highlightVisibleText() {
        guard let tlm = textView.textLayoutManager else { return }
        let ns = textView.text
        if let old = highlightedRange, let tr = textRange(NSIntersectionRange(old, NSRange(location: 0, length: ns.length))) {
            tlm.removeRenderingAttribute(.foregroundColor, for: tr)
            tlm.removeRenderingAttribute(.backgroundColor, for: tr)
        }
        highlightedRange = nil
        guard let r = visibleCharacterRange(), r.length > 0 else { return }
        highlightedRange = r
        if let highlighter {
            for part in lineIndex.ranges(in: r, withoutLinesLongerThan: ZSoftLongLine) {
                for t in highlighter.tokens(in: ns, range: part) {
                    if let tr = textRange(t.range) { tlm.addRenderingAttribute(.foregroundColor, value: Theme.color(for: t.kind), for: tr) }
                }
            }
        }
        if let search = searchHighlight {
            for m in search.matches(in: ns, range: r, limit: 5000) {
                if let tr = textRange(m) { tlm.addRenderingAttribute(.backgroundColor, value: Theme.searchMatch, for: tr) }
            }
        }
        if let (a, b) = bracketPair {
            for p in [a, b] where NSLocationInRange(p, r) {
                if let tr = textRange(NSRange(location: p, length: 1)) {
                    tlm.addRenderingAttribute(.backgroundColor, value: Theme.bracket, for: tr)
                }
            }
        }
    }

    private func updateBracketHighlight() {
        let old = bracketPair
        bracketPair = nil
        let sel = textView.selectedRange()
        if settings.highlightBrackets, sel.length == 0, !textView.hasMultiSelection {
            bracketPair = BracketMatcher.match(in: textView.text, caret: sel.location)
        }
        if old.map({ [$0.0, $0.1] }) != bracketPair.map({ [$0.0, $0.1] }) { invalidateHighlights() }
    }

    // MARK: NSTextLayoutManagerDelegate

    func textLayoutManager(_ textLayoutManager: NSTextLayoutManager, textLayoutFragmentFor location: NSTextLocation,
                           in textElement: NSTextElement) -> NSTextLayoutFragment {
        let f = InvisiblesLayoutFragment(textElement: textElement, range: textElement.elementRange)
        f.flag = invisiblesFlag
        paragraphsLaidOut += 1
        return f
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

/// Colors of the editor; dynamic system colors follow the light/dark appearance.
enum Theme {
    static func color(for kind: TokenKind) -> NSColor {
        switch kind {
        case .keyword: return keyword
        case .string: return string
        case .comment: return comment
        case .number: return number
        }
    }

    // Dark variants are lighter than the system colors, which are too dim on the gray-blue background (3.4:1).
    private static let keyword = dynamic(light: .systemPink, dark: color(0xFF8FB5))
    private static let string = dynamic(light: .systemRed, dark: color(0xFF9A85))
    private static let comment = dynamic(light: .systemGray, dark: color(0x9AA5BA))
    private static let number = dynamic(light: .systemBlue, dark: color(0x8EC2FF))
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

    private static func color(_ rgb: UInt32) -> NSColor { color(HexColor(rgb: rgb)) }

    private static func color(_ c: HexColor) -> NSColor {
        NSColor(srgbRed: CGFloat(c.red) / 255, green: CGFloat(c.green) / 255, blue: CGFloat(c.blue) / 255, alpha: 1)
    }

    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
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
