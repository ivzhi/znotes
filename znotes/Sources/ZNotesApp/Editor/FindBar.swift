import AppKit
import ZNotesCore

/// Find / replace bar above the editor: case, whole word, regex (with groups in the replacement), search in
/// selection, match counter and highlighting of every visible match.
final class FindBar: NSView, NSTextFieldDelegate {
    static let rowHeight: CGFloat = 30

    let findField = NSTextField()
    let replaceField = NSTextField()
    private let countLabel = NSTextField(labelWithString: "")
    let caseBox = NSButton(checkboxWithTitle: "Aa", target: nil, action: nil)
    let wordBox = NSButton(checkboxWithTitle: L("Слово", "Word"), target: nil, action: nil)
    let regexBox = NSButton(checkboxWithTitle: ".*", target: nil, action: nil)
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
    weak var editor: EditorController? {
        didSet {
            if oldValue !== editor { oldValue?.searchHighlight = nil; scope = nil; selectionBox.state = .off }
            refresh()
        }
    }
    private var countGeneration = 0
    private var refreshScheduled = false

    var height: CGFloat { isHidden ? 0 : (replaceMode ? 2 * Self.rowHeight : Self.rowHeight) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        findField.placeholderString = L("Найти", "Find")
        replaceField.placeholderString = L("Заменить на ($1, \\1 — группы)", "Replace with ($1, \\1 — groups)")
        for f in [findField, replaceField] {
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
        regexBox.toolTip = L("Регулярное выражение", "Regular expression")
        selectionBox.toolTip = L("Искать только в выделенном фрагменте", "Search only in the selected text")
        for b in [caseBox, wordBox, regexBox, selectionBox] {
            b.target = self
            b.action = #selector(optionChanged(_:))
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
        replaceButton = button(L("Заменить", "Replace"), #selector(replaceOne(_:)), L("Заменить и найти далее", "Replace and find next"))
        replaceAllButton = button(L("Заменить все", "Replace All"), #selector(replaceAll(_:)), L("Заменить все (одним шагом отмены)", "Replace all (one undo step)"))
        closeButton = button("✕", #selector(close(_:)), L("Закрыть (Esc)", "Close (Esc)"))
        closeButton.isBordered = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }

    override func layout() {
        super.layout()
        let h = Self.rowHeight
        let w = bounds.width
        let pad: CGFloat = 6
        var x = w - pad
        func right(_ v: NSView, _ width: CGFloat, row: Int) {
            x -= width
            v.frame = NSRect(x: x, y: CGFloat(row) * h + (h - 22) / 2, width: width, height: 22)
            x -= 4
        }
        right(closeButton, 22, row: 0)
        right(selectionBox, 96, row: 0)
        right(regexBox, 38, row: 0)
        right(wordBox, 62, row: 0)
        right(caseBox, 40, row: 0)
        right(nextButton, 30, row: 0)
        right(prevButton, 30, row: 0)
        right(countLabel, 90, row: 0)
        let fieldW = max(80, x - pad)
        findField.frame = NSRect(x: pad, y: (h - 22) / 2, width: fieldW, height: 22)
        replaceField.isHidden = !replaceMode
        replaceButton.isHidden = !replaceMode
        replaceAllButton.isHidden = !replaceMode
        if replaceMode {
            x = w - pad - 26
            right(replaceAllButton, 110, row: 1)
            right(replaceButton, 90, row: 1)
            replaceField.frame = NSRect(x: pad, y: h + (h - 22) / 2, width: max(80, x - pad), height: 22)
        }
    }

    // MARK: Showing

    func show(replace: Bool) {
        let wasHidden = isHidden
        replaceMode = replace || (replaceMode && !wasHidden)
        isHidden = false
        if let tv = editor?.textView {
            let sel = tv.selectedRange()
            // A short one-line selection becomes the pattern; a multi-line one becomes the search scope.
            if sel.length > 0 {
                let multiLine = tv.text.range(of: "\n", options: [], range: sel).location != NSNotFound
                if multiLine { if wasHidden { setScope(sel) } }
                else if sel.length < 500 { findField.stringValue = tv.text.substring(with: sel) }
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
        editor?.searchHighlight = nil
        onLayoutChange?()
        if let tv = editor?.textView { window?.makeFirstResponder(tv) }
    }

    private func setScope(_ r: NSRange?) {
        scope = r
        selectionBox.state = r == nil ? .off : .on
    }

    // MARK: Search

    var options: SearchOptions {
        SearchOptions(caseSensitive: caseBox.state == .on, wholeWord: wordBox.state == .on, regex: regexBox.state == .on)
    }

    /// Current search, or nil (empty or invalid pattern; the field turns red for an invalid regex).
    func makeSearch() -> TextSearch? {
        do {
            let s = try TextSearch(pattern: findField.stringValue, replacement: replaceField.stringValue, options: options)
            findField.textColor = .textColor
            return s
        } catch {
            findField.textColor = findField.stringValue.isEmpty ? .textColor : .systemRed
            return nil
        }
    }

    private var range: NSRange? {
        guard let scope, let tv = editor?.textView else { return nil }
        return NSIntersectionRange(scope, NSRange(location: 0, length: tv.text.length))
    }

    /// Re-highlights and re-counts (debounced to one pass per runloop turn).
    func refresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshScheduled = false
            self?.refreshNow()
        }
    }

    private func refreshNow() {
        guard !isHidden, let editor else { countLabel.stringValue = ""; return }
        let search = makeSearch()
        editor.searchHighlight = search
        countGeneration += 1
        guard let search else {
            countLabel.stringValue = findField.stringValue.isEmpty ? "" : L("ошибка", "invalid")
            return
        }
        let text = editor.textView.text
        let r = range
        if text.length < 2_000_000 {
            showCount(search.count(in: text, range: r))
        } else {
            // Large text: count on a snapshot off the main thread.
            countLabel.stringValue = "…"
            let gen = countGeneration
            let snapshot = text.copy() as! NSString
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let n = search.count(in: snapshot, range: r)
                DispatchQueue.main.async {
                    guard let self, self.countGeneration == gen else { return }
                    self.showCount(n)
                }
            }
        }
    }

    private func showCount(_ n: Int) {
        guard let tv = editor?.textView else { return }
        countLabel.stringValue = n == 0 ? L("нет совпадений", "no matches") : "\(currentIndexText(tv))\(n)"
        countLabel.textColor = n == 0 && !findField.stringValue.isEmpty ? .systemRed : .secondaryLabelColor
    }

    private func currentIndexText(_ tv: ZTextView) -> String {
        guard let search = makeSearch(), tv.text.length < 2_000_000 else { return "" }
        let sel = tv.selectedRange()
        guard sel.length > 0, search.replacement(forMatchAt: sel, in: tv.text) != nil else { return "" }
        let before = search.count(in: tv.text, range: NSRange(location: range?.location ?? 0,
                                                              length: sel.location - (range?.location ?? 0)))
        return "\(before + 1) / "
    }

    @objc func findNext(_ sender: Any?) { find(forward: true) }
    @objc func findPrevious(_ sender: Any?) { find(forward: false) }

    func find(forward: Bool) {
        guard let tv = editor?.textView else { return }
        if isHidden && findField.stringValue.isEmpty { show(replace: false); return }
        guard let search = makeSearch() else { NSSound.beep(); return }
        let sel = tv.selectedRange()
        let m = forward ? search.next(in: tv.text, from: NSMaxRange(sel), range: range)
                        : search.previous(in: tv.text, before: sel.location, range: range)
        guard let m else { NSSound.beep(); refresh(); return }
        select(m, in: tv)
    }

    private func select(_ m: NSRange, in tv: ZTextView) {
        tv.collapseMultiSelection()
        tv.setSelectedRange(m)
        tv.scrollRangeToVisible(m)
        tv.showFindIndicator(for: m)
        refresh()
    }

    /// Replaces the selected match (if the selection is one) and moves to the next match.
    @objc func replaceOne(_ sender: Any?) {
        guard let tv = editor?.textView, let search = makeSearch() else { NSSound.beep(); return }
        let sel = tv.selectedRange()
        if let rep = search.replacement(forMatchAt: sel, in: tv.text) {
            let n = (rep as NSString).length
            tv.apply([TextEdit(sel, rep)], selection: [NSRange(location: sel.location + n, length: 0)],
                     actionName: L("Замена", "Replace"))
            if let s = scope { scope = NSRange(location: s.location, length: max(0, s.length + n - sel.length)) }
        }
        find(forward: true)
    }

    /// Replaces every match (in the selection scope, if set) as one undo step.
    @objc func replaceAll(_ sender: Any?) {
        guard let tv = editor?.textView, let search = makeSearch() else { NSSound.beep(); return }
        let result = search.replaceAll(in: tv.text, range: range)
        guard let edit = result.edit else { NSSound.beep(); refresh(); return }
        tv.collapseMultiSelection()
        let keep = tv.selectedRange()
        tv.apply([edit], selection: [NSRange(location: min(keep.location, tv.text.length + edit.delta), length: 0)],
                 actionName: L("Заменить все", "Replace All"))
        if let s = scope { scope = NSRange(location: s.location, length: max(0, s.length + edit.delta)) }
        refresh()
        countLabel.stringValue = L("заменено: \(result.count)", "replaced: \(result.count)")
    }

    func useSelectionForFind() {
        guard let tv = editor?.textView else { return }
        let sel = tv.selectedRange()
        guard sel.length > 0 else { return }
        findField.stringValue = tv.text.substring(with: sel)
        regexBox.state = .off
        refresh()
    }

    @objc private func optionChanged(_ sender: NSButton) {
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
        if (obj.object as? NSTextField) === findField, let tv = editor?.textView, let search = makeSearch(),
           tv.text.length < 20_000_000,
           let m = search.next(in: tv.text, from: tv.selectedRange().location, range: range) {
            tv.collapseMultiSelection()
            tv.setSelectedRange(m)
            tv.scrollRangeToVisible(m)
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
