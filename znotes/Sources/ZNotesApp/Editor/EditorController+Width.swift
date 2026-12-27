import AppKit

/// The row that stays at the top of the screen while the text gets narrower or wider.
struct TopRow {
    /// The character that began the row before the first of the changes. The rows begin at other characters at every
    /// width: taking the new one each time would move the text up a little at every step of a drag.
    var offset: Int
    /// How far the row is scrolled above the edge.
    var dy: CGFloat
    /// The scroll position was the one restored from the session (see `RestoredScroll`).
    var isRestored: Bool
    /// The scroll position that puts it there.
    var y: CGFloat = 0
    /// How many of the next layouts may still move it: TextKit goes on correcting its heights of the text above.
    var layoutsToCheck = 3
}

/// With wrapping on, a new width gives every line other rows, and the same height is another place in the text.
extension EditorController {
    /// Called before the wrapped text gets another width: what is on the screen now has to stay there.
    func textWidthWillChange() {
        // The next width before the text was laid out for the last one: the rows are still the ones before both.
        guard textView.topToPutBack == nil else { return }
        // Not in the middle of an edit: the rows are the ones before it, and TextKit must not lay anything out.
        guard textView.textStorage?.editedMask.isEmpty ?? true, let top = topToKeep() else { return }
        textView.topToPutBack = top
    }

    /// The row at the top of the screen; nil at the start of the text.
    func topToKeep() -> TopRow? {
        guard let row = topRow() else { return nil }
        // The user has not scrolled since the last change while the character is still in the top row.
        let shown = textView.rows(in: scrollView.contentView.bounds).first?.range ?? NSRange()
        var top = TopRow(offset: row.offset, dy: row.dy, isRestored: isAtRestoredScroll)
        if let kept = textView.keptTop, NSLocationInRange(kept.offset, shown) {
            top.offset = kept.offset
            // AppKit scrolls to whole pixels: taken anew each time, the difference would add up to a row.
            if abs(kept.dy - row.dy) <= 1 { top.dy = kept.dy }
        }
        return top
    }

    /// An edit gave the line numbers one digit more or less, and with it the text another width. The ruler gets it when
    /// the whole command is over: a new width drops the layout, the view is as low as the window until the next one, and
    /// AppKit, which scrolls to the caret at the end of the command, would go to the start of the file.
    func scheduleLineNumberWidth() {
        guard !lineNumberWidthScheduled else { return }
        lineNumberWidthScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lineNumberWidthScheduled = false
            if self.ruler.digitsChanged { self.fitLineNumberWidth() }
        }
    }

    private func fitLineNumberWidth() {
        // Without wrapping the rows stay the same, and a hidden tab keeps its place by itself (see `HiddenTop`).
        guard settings.wrapLines, scrollView.window != nil else { return ruler.invalidateThickness() }
        let hadCaret = isCaretOnScreen // also lays out the edited text: `textWidthWillChange` needs its rows
        ruler.invalidateThickness()
        // macOS 15 does not always make the text wider when the numbers get narrower.
        fitWrappedWidth()
        scrollView.layoutSubtreeIfNeeded()
        // The top row stays, but the rows above the caret may have become more.
        if hadCaret, !isCaretOnScreen { textView.scrollRangeToVisible(NSRange(location: textView.selectedRange().location, length: 0)) }
    }

    /// The row of the caret is seen whole.
    private var isCaretOnScreen: Bool {
        let caret = textView.selectedRange().location, visible = textView.visibleRect
        return textView.visibleRows().contains { row in
            (NSLocationInRange(caret, row.range) || caret == NSMaxRange(row.range) && caret == textView.text.length)
                && row.minY >= visible.minY - 1 && row.maxY <= visible.maxY + 1
        }
    }

    /// Called when the text is laid out for the new width.
    func putTopBack() {
        guard let top = textView.topToPutBack else { return }
        textView.topToPutBack = nil
        putBack(top)
    }

    func putBack(_ top: TopRow) {
        guard top.offset <= textView.text.length else { return }
        scrollRow(at: top.offset, by: top.dy)
        keep(top)
    }

    /// Called after the next layouts. Somebody who has scrolled since then wants another place.
    func keepTopInPlace() {
        guard var top = textView.keptTop, top.layoutsToCheck > 0, abs(scrollView.contentView.bounds.minY - top.y) <= 1 else { return }
        top.layoutsToCheck -= 1
        keep(top)
    }

    /// TextKit may draw the row a few points away from the place it named: enough to lose a row of which only its last
    /// points are seen. The drawn one counts.
    private func keep(_ top: TopRow) {
        let clip = scrollView.contentView
        for _ in 0..<4 {
            textView.layoutViewport()
            guard let row = textView.drawnRows.first(where: { NSLocationInRange(top.offset, $0.range) }) else {
                // After a large edit the corrected heights may take the row off the screen.
                let y = clip.bounds.minY
                scrollRow(at: top.offset, by: top.dy)
                if clip.bounds.minY == y { break }
                continue
            }
            // Not past the end of the text, the same as `scrollRow`: a wider text has fewer rows.
            let end = textView.frame.height + clip.contentInsets.bottom - clip.bounds.height
            let y = max(0, min(row.minY + min(top.dy, row.height - 1), end))
            if abs(clip.bounds.minY - y) <= 0.5 { break }
            scroll(toY: y)
        }
        textView.keptTop = top
        textView.keptTop?.y = clip.bounds.minY
        if top.isRestored { restored?.y = clip.bounds.minY }
    }
}
