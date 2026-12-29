import AppKit
import ZNotesCore

/// What the editor remembers about the scroll position it restored.
struct RestoredScroll {
    /// Where the restored position put the text.
    var y: CGFloat
    /// `Document.contentVersion` at that time: after an edit the saved line may be another one.
    var version: Int
    /// The place that is still being checked; nil when the checks are over.
    var pending: ScrollAnchor?
}

/// The row at the top of a tab that is not on the screen. TextKit may correct its estimates of the heights meanwhile: the
/// same height is then another place in the text, and nothing puts the row back.
struct HiddenTop {
    /// The character that starts the row; it moves with the edits of the hidden text.
    var offset: Int
    /// How far the row is scrolled above the edge.
    var dy: CGFloat
    /// The scroll position it belongs to: after another one (a plugin scrolled the tab) the row is a new one.
    var y: CGFloat

    /// `edits` are in the text before them, from first to last, and are made at once. A row inside a replaced part stays as
    /// far from its start as it was: a plugin that formats a file replaces all of it.
    mutating func move(byEdits edits: [TextEdit]) {
        var delta = 0
        for edit in edits where edit.range.location < offset {
            if offset < NSMaxRange(edit.range) {
                offset = edit.range.location + min(offset - edit.range.location, edit.replacement.utf16.count)
                break
            }
            delta += edit.delta
        }
        offset += delta
    }
}

/// The place in the file after a restart, or when a closed tab or window comes back.
extension EditorController {
    /// Restores selection and scroll position from the session once the view is in a window.
    func restoreViewState() {
        // At launch the views have no size yet, and heights depend on the width.
        textView.window?.layoutIfNeeded()
        let len = textView.text.length
        let sel = document.restoredSelection
        let loc = min(max(0, sel.location), len)
        let selLen = min(max(0, sel.length), len - loc)
        textView.setSelectedRange(NSRange(location: loc, length: selLen))
        guard document.restoredTop != nil || document.restoredScrollY > 0 else {
            textView.scrollRangeToVisible(textView.selectedRange())
            keepTop()
            restored = RestoredScroll(y: scrollView.contentView.bounds.minY, version: document.contentVersion)
            return
        }
        scrollToLineStart()
        applyRestoredScroll()
    }

    /// Puts the row saved in the session to the top of the screen.
    func applyRestoredScroll() {
        if document.restoredTop == nil {
            // A session of an older version has only a height. It is an estimate: the row it gives now is the place.
            textView.sizeToFit()
            scroll(toY: document.restoredScrollY)
            textView.layoutViewport()
            keepTop()
        }
        guard let top = document.restoredTop ?? topAnchor() else { return }
        restores += 1
        place(top, checks: 6)
    }

    /// From here on the row counts, not the height. An empty tab whose file could not be read has no rows to go by: the
    /// saved height is used when the file comes.
    private func keepTop() {
        if !document.needsLoadFromDisk { document.restoredTop = topAnchor() }
    }

    /// The row at the top of the screen, as it is drawn; nil when the editor has no size.
    func topAnchor() -> ScrollAnchor? {
        if let top = topWhileHidden() { return anchor(at: top.offset, dy: top.dy) }
        // Asked in the middle of restoring (the session is written, the app quits): the place it is going to.
        if let pending = restored?.pending, isAtRestoredScroll { return pending }
        guard textView.visibleRect.height > 0, let row = textView.visibleRows().first else { return nil }
        return anchor(at: row.range.location, dy: scrollView.contentView.bounds.minY - row.minY)
    }

    private func anchor(at offset: Int, dy: CGFloat) -> ScrollAnchor {
        let line = lineIndex.line(at: offset)
        return ScrollAnchor(line: line, column: offset - lineIndex.start(ofLine: line), dy: Double(dy))
    }

    // MARK: A hidden tab

    /// Called before the tab leaves the screen, while the rows are the ones the user sees.
    func willHide() {
        textView.finishComposition()
        hiddenTop = nil
        let clip = scrollView.contentView.bounds
        guard clip.height > 0 else { return }
        if let pending = restored?.pending, isAtRestoredScroll {
            hiddenTop = HiddenTop(offset: location(line: pending.line, column: pending.column), dy: CGFloat(pending.dy), y: clip.minY)
            return
        }
        // The rows as they were drawn: a layout of the views now would be one more in the middle of switching tabs.
        if textView.drawnRows.first.map({ $0.range.location > 0 && $0.minY > clip.minY }) ?? true || textView.rows(in: clip).isEmpty {
            textView.layoutViewport() // scrolled, and not drawn there yet
        }
        guard let row = textView.rows(in: clip).first else { return }
        hiddenTop = HiddenTop(offset: row.range.location, dy: clip.minY - row.minY, y: clip.minY)
    }

    /// A panel stands in place of the text, or does not any more. The text keeps its row as in a hidden tab: a view that is
    /// hidden has no visible rows to ask for.
    func setCovered(_ on: Bool) {
        guard scrollView.isHidden != on else { return }
        if on {
            willHide()
            restored = nil // the row is known, nothing is left to check in a hidden text
            scrollView.isHidden = true
        } else {
            _ = topWhileHidden() // a plugin may have scrolled the text
            scrollView.isHidden = false
            putHiddenTopBack()
        }
    }

    /// Called when the tab leaves the screen. A covered text has its row already; it will be covered again if it has to.
    func leaveScreen() {
        if !scrollView.isHidden { willHide() }
        scrollView.removeFromSuperview()
        scrollView.isHidden = false
    }

    /// The row the tab had when it was hidden, until it is put back; nil on the screen and in a tab nobody has seen.
    func topWhileHidden() -> HiddenTop? {
        guard hiddenTop != nil else { return nil }
        if !isAtHiddenTop { // scrolled since
            // Behind a panel: a hidden view lays out no rows. Nothing is drawn in between.
            let isCovered = scrollView.isHidden
            if isCovered { scrollView.isHidden = false }
            willHide()
            if isCovered { scrollView.isHidden = true }
        }
        return hiddenTop
    }

    /// AppKit moves the view to a whole pixel when it gets into a window or leaves it: less than a point is not scrolling.
    private var isAtHiddenTop: Bool { hiddenTop.map { abs($0.y - scrollView.contentView.bounds.minY) < 1 } ?? false }

    /// The tab is on the screen again: the row it was left at is at the top, whatever its height is now.
    func putHiddenTopBack() {
        guard let top = hiddenTop else { return }
        // Scrolled while hidden: that is the place now. Another width: `putTopBack` does the same.
        let stays = isAtHiddenTop && textView.topToPutBack == nil
        hiddenTop = nil
        guard stays, let row = textView.visibleRows().first,
              !NSLocationInRange(top.offset, row.range) || abs(top.y - row.minY - top.dy) > 1 else { return }
        restores += 1
        place(anchor(at: top.offset, dy: top.dy), checks: 6)
    }

    /// TextKit corrects its estimates while the window is being drawn and moves the row away, so it is put back a few
    /// times, unless the user has scrolled, typed or moved the caret.
    private func place(_ top: ScrollAnchor, checks: Int) {
        // In a file that has become shorter: its end.
        let line = lineIndex.contentRange(ofLine: min(top.line, lineIndex.lineCount - 1))
        textView.layoutViewport()
        scrollRow(at: line.location + min(top.column, line.length), by: CGFloat(top.dy))
        textView.layoutViewport()
        let version = document.contentVersion, restore = restores, selection = textView.selectedRange()
        restored = RestoredScroll(y: scrollView.contentView.bounds.minY, version: version, pending: checks > 0 ? top : nil)
        guard checks > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak document] in
            // The tab may be closed by then; `self.document` does not keep it alive.
            guard let self, document != nil, self.restores == restore else { return }
            guard self.isAtRestoredScroll, self.textView.selectedRange() == selection else {
                self.restored?.pending = nil
                return
            }
            self.place(top, checks: checks - 1)
        }
    }

    /// The user has not scrolled or edited the text since the position was restored. A shift of less than a row is not
    /// scrolling: at the end of a file AppKit itself moves the view by a few points when the estimates change.
    var isAtRestoredScroll: Bool {
        guard let restored, restored.version == document.contentVersion else { return false }
        return abs(scrollView.contentView.bounds.minY - restored.y) < (textView.drawnRows.first?.height ?? 12)
    }

    /// The wheel, the trackpad or the scroller: even a shift of a point is the user's.
    func forgetRestoredScrollWhenUserScrolls() {
        for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(userScrolled), name: name, object: scrollView)
        }
    }

    @objc private func userScrolled() { restored = nil }
}
