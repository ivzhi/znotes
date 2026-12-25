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
}

/// With wrapping on, a new width gives every line other rows, and the same height is another place in the text.
extension EditorController {
    /// Called before the wrapped text gets another width: what is on the screen now has to stay there.
    func textWidthWillChange() {
        // The next width before the text was laid out for the last one: the rows are still the ones before both.
        guard textView.topToPutBack == nil else { return }
        // Not in the middle of an edit (one more digit in the line numbers): the rows are the ones before it, and TextKit
        // must not lay anything out.
        guard textView.textStorage?.editedMask.isEmpty ?? true, let row = topRow() else { return }
        // The user has not scrolled since the last change while the character is still in the top row.
        let shown = textView.rows(in: scrollView.contentView.bounds).first?.range ?? NSRange()
        var top = TopRow(offset: row.offset, dy: row.dy, isRestored: isAtRestoredScroll)
        if let kept = textView.keptTop, NSLocationInRange(kept.offset, shown) {
            top.offset = kept.offset
            // AppKit scrolls to whole pixels: taken anew each time, the difference would add up to a row.
            if abs(kept.dy - row.dy) <= 1 { top.dy = kept.dy }
        }
        textView.topToPutBack = top
    }

    /// Called when the text is laid out for the new width.
    func putTopBack() {
        guard let top = textView.topToPutBack else { return }
        textView.topToPutBack = nil
        guard top.offset <= textView.text.length else { return }
        scrollRow(at: top.offset, by: top.dy)
        // TextKit may draw the row a few points away from the place it named: enough to lose a row of which only its last
        // points are seen. The drawn one counts.
        for _ in 0..<4 {
            textView.layoutViewport()
            guard let row = textView.drawnRows.first(where: { NSLocationInRange(top.offset, $0.range) }) else { break }
            // Not past the end of the text, the same as `scrollRow`: a wider text has fewer rows.
            let clip = scrollView.contentView
            let end = textView.frame.height + clip.contentInsets.bottom - clip.bounds.height
            let y = max(0, min(row.minY + min(top.dy, row.height - 1), end))
            if abs(clip.bounds.minY - y) <= 0.5 { break }
            scroll(toY: y)
        }
        textView.keptTop = top
        if top.isRestored { restored?.y = scrollView.contentView.bounds.minY }
    }
}
