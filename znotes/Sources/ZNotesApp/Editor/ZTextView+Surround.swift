import AppKit
import ZNotesCore

/// A bracket or a quote typed over a selection goes around it (`surroundSelection` of the settings), and the same text
/// stays selected inside. The rule is `Surround`. Only the keyboard comes here: paste, replacements and input methods give
/// the place to replace or mark their text.
extension ZTextView {
    /// False: there is nothing to surround, and `typed` is inserted as any text is.
    func surroundSelection(typing typed: String) -> Bool {
        // Ordinary typing has no selection, and this is all it pays.
        guard selectedRange().length > 0 || block != nil || !extraRanges.isEmpty,
              options.surroundSelection, isEditable, let document = (delegate as? EditorController)?.document else { return false }
        let kind = Surround.kind(language: document.language,
                                 fileExtension: ((document.fileURL?.lastPathComponent ?? document.suggestedName ?? "") as NSString).pathExtension)
        func closing(_ range: NSRange) -> String? { Surround.closing(for: typed, over: range, in: text, kind: kind) }
        if let cell = tableCell { return surround(in: cell, typed, closing: closing(selectedRange())) }
        if block != nil || !extraRanges.isEmpty { return surroundEach(typed, closing: closing) }

        let selected = wholeBreaks(selectedRange())
        guard let closing = closing(selected) else { return false }
        let inner = NSRange(location: selected.location + typed.utf16.count, length: selected.length)
        // Two insertions: the selected text is not copied, however long it is.
        apply([TextEdit(NSRange(location: selected.location, length: 0), typed),
               TextEdit(NSRange(location: NSMaxRange(selected), length: 0), closing)],
              selection: [inner], actionName: L("Ввод", "Typing"))
        return true
    }

    /// An end of a selection is inside a CRLF only after a search: the break stays whole.
    private func wholeBreaks(_ r: NSRange) -> NSRange {
        guard r.length > 0 else { return r }
        let start = r.location - (isInsideCRLF(r.location) ? 1 : 0)
        let end = NSMaxRange(r) + (isInsideCRLF(NSMaxRange(r)) ? 1 : 0)
        return NSRange(location: start, length: end - start)
    }

    /// The table puts the text into the cell by its own rules.
    private func surround(in cell: TableCell, _ typed: String, closing: String?) -> Bool {
        let selected = selectedRange()
        guard let closing, NSIntersectionRange(selected, cell.shown) == selected else { return false }
        return changeCell(selected, to: typed + text.substring(with: selected) + closing, actionName: L("Ввод", "Typing"),
                          selectsInside: (closing.utf16.count, selected.length))
    }

    /// Several carets or a block: every selection is surrounded, and at an empty one `typed` is just typed.
    private func surroundEach(_ typed: String, closing: (NSRange) -> String?) -> Bool {
        let segments = block.map { blockEditor.segments($0) }
        let places = segments?.map { (range: $0.range, pad: $0.virtualBefore) }
            ?? MultiCursor.normalize(allSelectionRanges).map { (range: wholeBreaks($0), pad: 0) }
        guard places.contains(where: { closing($0.range) != nil }) else { return false }

        var edits: [TextEdit] = [], inner: [NSRange] = [], shift = 0
        for (range, pad) in places {
            if let closing = closing(range) {
                edits.append(TextEdit(NSRange(location: range.location, length: 0), typed))
                edits.append(TextEdit(NSRange(location: NSMaxRange(range), length: 0), closing))
                inner.append(NSRange(location: range.location + shift + typed.utf16.count, length: range.length))
                shift += typed.utf16.count + closing.utf16.count
            } else {
                let new = String(repeating: " ", count: pad) + typed
                edits.append(TextEdit(range, new))
                inner.append(NSRange(location: range.location + shift + new.utf16.count, length: 0))
                shift += new.utf16.count - range.length
            }
        }

        let before = SelectionState(block: block, ranges: allSelectionRanges)
        undoManager?.beginUndoGrouping()
        defer { undoManager?.endUndoGrouping() }
        // One entry ahead of the edit and one after it, as for the selection in `apply`.
        keep(before, restoredOnUndo: true)
        guard apply(edits, selection: [inner[0]], actionName: L("Ввод", "Typing")) else { return true }
        // The edit has dropped the block. It comes back only while it can show the same texts: a short line or a tab may
        // not let it.
        if var moved = before.block {
            moved.anchorColumn += typed.utf16.count
            moved.headColumn += typed.utf16.count
            if blockEditor.segments(moved).map(\.range) == inner { setBlock(moved) } else { setSelections(inner) }
        } else {
            setSelections(inner)
        }
        keep(SelectionState(block: block, ranges: allSelectionRanges), restoredOnUndo: false)
        return true
    }

    private struct SelectionState {
        var block: BlockSelection?
        var ranges: [NSRange]
    }

    /// `apply` keeps only the primary selection in the history; ⌘Z and ⇧⌘Z bring back the others, too.
    private func keep(_ state: SelectionState, restoredOnUndo: Bool) {
        undoManager?.registerUndo(withTarget: self) { view in
            if let manager = view.undoManager, restoredOnUndo ? manager.isUndoing : manager.isRedoing {
                if let block = state.block { view.setBlock(block) } else { view.setSelections(state.ranges) }
            }
            view.keep(state, restoredOnUndo: restoredOnUndo)
        }
    }
}
