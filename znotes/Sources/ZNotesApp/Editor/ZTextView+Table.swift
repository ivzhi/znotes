import AppKit
import ZNotesCore
import ZNotesPlugins

/// The cell of a grid the cursor of the main text view is in.
struct TableCell {
    var table: DecorationStore.WidgetID
    /// Of the table, in the document.
    var range: NSRange
    var grid: TableGrid
    var index: Int
    /// The source shown and edited, in the document.
    var shown: NSRange

    var row: Int { index / grid.columns }
    var column: Int { index % grid.columns }
    var isInHeader: Bool { row == 0 }
}

/// The cell a redo brings the first text back to.
struct HistoryCell {
    var row: Int, column: Int
    /// So much of the edit follows the caret.
    var tail: Int
}

/// Typing and commands with the cursor in a cell. The cursor and the text are those of the document; `TableCellEditor` only
/// shows them. So the same rules act for the keys, the menus, plugins, and wherever the focus is.
extension ZTextView {
    var tableCell: TableCell? { decorations?.activeCell }
    var isInTableCell: Bool { tableCell != nil }

    /// An input method composes here or in a cell.
    var isComposing: Bool { hasMarkedText() || decorations?.cellEditor?.isComposing == true }

    /// The focus is in the text, also when it is in a cell of a table.
    var hasTextFocus: Bool {
        guard let first = window?.firstResponder else { return false }
        return first === self || first === decorations?.cellEditor
    }

    // MARK: Editing

    /// Puts `s` in place of `range` of the document, a part of `known` or else of the cell with the cursor, by the rules of
    /// `TableGrid.change`.
    /// Without a name it is typing: letters one after another are one step of Undo. `selects`: the new text is selected.
    /// `selectsInside`: `length` characters of it that are followed by `after` more, also after ⇧⌘Z (needs a name).
    @discardableResult
    func changeCell(_ range: NSRange, to s: String, actionName: String? = nil, selects: Bool = false,
                    selectsInside inside: (after: Int, length: Int)? = nil, in known: TableCell? = nil) -> Bool {
        guard isEditable, let cell = known ?? tableCell else { return false }
        guard let change = cell.grid.change(cell.index, shown: cell.shown, replacing: range, with: s, in: text, at: cell.range.location) else { return false }
        let isDeletion = s.isEmpty, old = selectedRange(), edit = change.edits[0]
        let inner = inside.map { NSRange(location: change.caret - $0.after - $0.length, length: $0.length) }
        decorations?.expect(change, in: cell.table)
        defer { decorations?.expect(nil, in: cell.table) }
        if actionName == nil, change.edits.count == 1 {
            if cell.grid.cells[cell.index].missing != nil {
                let tail = edit.range.location + edit.replacement.utf16.count - change.caret
                keepForRedo(HistoryCell(row: cell.row, column: cell.column, tail: tail))
            }
            let isOneCharacter = edit.replacement.isEmpty && old.length == 0 && NSMaxRange(edit.range) == old.location
                && text.rangeOfComposedCharacterSequence(at: edit.range.location) == edit.range
            if isOneCharacter { typeBackspace() } else { typePlain(edit.replacement, at: edit.range == old ? NSRange(location: NSNotFound, length: 0) : edit.range) }
        } else {
            apply(change.edits, selection: [inner ?? NSRange(location: change.caret, length: 0)],
                  actionName: actionName ?? (isDeletion ? L("Удаление", "Delete") : L("Ввод", "Typing")))
        }
        let end = min(change.caret, text.length)
        // A bar at the start of the line goes before the cell.
        let isMoved = change.grid.cells[change.cell].place.location != cell.grid.cells[cell.index].place.location
        let length = selects ? max(0, end - range.location - (isMoved ? 2 : 0)) : 0
        let caret = inner ?? NSRange(location: end - length, length: length)
        if selectedRange() != caret { setSelectedRange(caret) }
        decorations?.flush()
        return true
    }

    /// The cell editor moved its cursor.
    func selectInCell(_ range: NSRange) {
        if selectedRange() != range || hasMultiSelection { setSelectedRange(range) }
    }

    /// Only the selection of a cell, for a command that changes text. nil: not in a cell; empty: nothing is selected.
    var selectionInCell: NSRange? { tableCell.map { NSIntersectionRange(selectedRange(), $0.shown) } }

    // MARK: Keys

    /// The keys of a table. Everything else is done by the editor of the cell, in its own lines. Returns false when there is
    /// no cell.
    func doCellCommand(_ selector: Selector) -> Bool {
        decorations?.flush()
        guard let decorations, let cell = tableCell, let editor = decorations.cellEditor else { return false }
        let sel = selectedRange(), isCaret = sel.length == 0
        switch selector {
        case #selector(insertTab(_:)):
            if cell.index + 1 < cell.grid.cells.count { go(to: cell.index + 1, of: cell) } else { act(.addRow, on: cell) }
        case #selector(insertBacktab(_:)):
            if cell.index > 0 { go(to: cell.index - 1, of: cell) }
        case #selector(insertNewline(_:)):
            if keyModifiers().contains(.shift) { changeCell(sel, to: "<br>") }
            else if cell.row + 1 < cell.grid.rows { go(to: cell.index + cell.grid.columns, of: cell) }
            else { leaveDown(cell) }
        case #selector(insertLineBreak(_:)), #selector(insertNewlineIgnoringFieldEditor(_:)):
            changeCell(sel, to: "<br>")
        case #selector(cancelOperation(_:)):
            leaveDown(cell)
        case #selector(moveLeft(_:)) where isCaret && sel.location <= cell.shown.location:
            if cell.index > 0 { go(to: cell.index - 1, of: cell, atEnd: true) } else { leaveUp(cell) }
        case #selector(moveRight(_:)) where isCaret && sel.location >= NSMaxRange(cell.shown):
            if cell.index + 1 < cell.grid.cells.count { go(to: cell.index + 1, of: cell, atEnd: false) } else { leaveDown(cell) }
        case #selector(moveUp(_:)) where !editor.hasLine(above: true):
            if cell.row > 0 { go(to: cell.index - cell.grid.columns, of: cell, under: caretRect(at: sel.location), fromAbove: false) } else { leaveUp(cell) }
        case #selector(moveDown(_:)) where !editor.hasLine(above: false):
            if cell.row + 1 < cell.grid.rows { go(to: cell.index + cell.grid.columns, of: cell, under: caretRect(at: NSMaxRange(sel)), fromAbove: true) } else { leaveDown(cell) }
        // To the ends of the document and by screens: out of the table.
        case #selector(moveToBeginningOfDocument(_:)), #selector(moveToEndOfDocument(_:)),
             #selector(moveToBeginningOfDocumentAndModifySelection(_:)), #selector(moveToEndOfDocumentAndModifySelection(_:)):
            return false
        default:
            let name = NSStringFromSelector(selector)
            if name.hasPrefix("scroll") || name.hasPrefix("page") { return false }
            editor.perform(selector)
        }
        return true
    }

    private func act(_ action: TableAction, on cell: TableCell) {
        guard let document = (delegate as? EditorController)?.document else { return }
        Document.widgetHost?.widgetUsed(cell.table, in: document, action: action.rawValue)
    }

    /// With `atEnd` nil the whole text of the cell is not selected, and the caret goes after it.
    private func go(to index: Int, of cell: TableCell, atEnd: Bool = true) {
        decorations?.choose(index, of: cell.grid)
        let r = cell.grid.cells[index].range
        setSelectedRange(NSRange(location: cell.range.location + (atEnd ? NSMaxRange(r) : r.location), length: 0))
        // Missing cells are all at one place of the text: another one, and the same selection.
        decorations?.selectionChanged()
        scrollRangeToVisible(selectedRange())
    }

    private func go(to index: Int, of cell: TableCell, under caret: NSRect?, fromAbove: Bool) {
        go(to: index, of: cell)
        guard let caret, let at = decorations?.location(x: caret.minX, inFirstLine: fromAbove) else { return }
        setSelectedRange(NSRange(location: at, length: 0))
        scrollRangeToVisible(selectedRange())
    }

    /// Under the table. When nothing is there the file gets an empty line (FR-T6).
    private func leaveDown(_ cell: TableCell) {
        decorations?.cellEditor?.finishComposition()
        goBelow(NSMaxRange(tableCell?.range ?? cell.range))
    }

    /// Puts the cursor at the start of the line after the one with `end`. When there is none the file gets an empty line.
    private func goBelow(_ end: Int) {
        let line = lineIndex.line(at: end)
        if line + 1 < lineIndex.lineCount {
            setSelectedRange(NSRange(location: lineIndex.start(ofLine: line + 1), length: 0))
        } else if isEditable {
            let eol = lineEnding.sequence
            apply([TextEdit(NSRange(location: text.length, length: 0), eol)], selection: [NSRange(location: text.length + eol.utf16.count, length: 0)],
                  actionName: L("Ввод", "Typing"))
        }
        scrollRangeToVisible(selectedRange())
    }

    /// Esc in the source of a widget with its view under it (`ZN_WIDGET_BELOW`), and ↓ in its last row when that is the last
    /// one of the file. Everywhere else ↓ goes over the view by itself and keeps its column. `false`: the key means something else.
    func leaveSource(_ selector: Selector) -> Bool {
        let isEscape = selector == #selector(cancelOperation(_:))
        guard isEscape || selector == #selector(moveDown(_:)), !hasMarkedText(), !hasMultiSelection, let decorations else { return false }
        let selection = selectedRange()
        guard isEscape || selection.length == 0, let source = decorations.sourceAboveWidget(at: selection.location) else { return false }
        if !isEscape {
            guard isEditable, lineIndex.line(at: NSMaxRange(source) - 1) + 1 == lineIndex.lineCount else { return false }
            let caret = visibleRows().first { NSLocationInRange(selection.location, $0.range) }
            guard caret.map({ NSMaxRange($0.range) >= text.length }) ?? (selection.location == text.length) else { return false }
        }
        goBelow(NSMaxRange(source) - 1)
        return true
    }

    private func leaveUp(_ cell: TableCell) {
        let line = lineIndex.line(at: cell.range.location)
        guard line > 0 else { return }
        setSelectedRange(NSRange(location: lineIndex.contentEnd(ofLine: line - 1), length: 0))
        scrollRangeToVisible(selectedRange())
    }

    /// An arrow that came from the text around to a table goes into a cell. `old` is the caret before the key. Returns what
    /// puts it there; nil: no table is on the way.
    func enterTable(from old: NSRange, caret: NSRect?, by selector: Selector) -> (() -> Void)? {
        guard let decorations, decorations.hasTables, old.length == 0, !hasMultiSelection else { return nil }
        let new = selectedRange()
        guard new.length == 0, new != old else { return nil }
        let isVertical = [#selector(moveUp(_:)), #selector(moveDown(_:))].contains(selector), isDown = new.location > old.location
        let way = NSRange(location: min(old.location, new.location), length: abs(new.location - old.location))
        guard let table = isVertical ? decorations.firstTable(on: way, forward: isDown) : decorations.shownTable(at: NSRange(location: new.location, length: 0)),
              old.location < table.range.location || old.location > NSMaxRange(table.range) else { return nil }
        let grid = table.grid, index: Int
        if isVertical {
            let column = caret.flatMap { decorations.column(x: $0.minX, of: table) } ?? 0
            index = isDown ? column : (grid.rows - 1) * grid.columns + column
        } else {
            index = isDown ? 0 : grid.cells.count - 1
        }
        let cell = TableCell(table: table.id, range: table.range, grid: grid, index: index, shown: NSRange())
        return { [self] in
            if isVertical { go(to: index, of: cell, under: caret, fromAbove: isDown) } else { go(to: index, of: cell, atEnd: !isDown) }
        }
    }

    // MARK: Text right under a table

    /// The first text on a blank line tight under a grid would become a row of the table, so it gets an empty line above, and
    /// one below when text follows. nil: nothing of the kind. The places are in the text before the edits.
    func breaksUnderTable(at caret: NSRange) -> (above: TextEdit, below: TextEdit?)? {
        guard let decorations, decorations.hasTables, isEditable, caret.length == 0, !hasMultiSelection else { return nil }
        let line = lineIndex.line(at: caret.location), content = lineIndex.contentRange(ofLine: line)
        func isBlank(_ l: Int) -> Bool { text.substring(with: lineIndex.contentRange(ofLine: l)).allSatisfy { $0 == " " || $0 == "\t" } }
        guard line > 0, content.length < 1_000, isBlank(line) else { return nil }
        let end = lineIndex.contentEnd(ofLine: line - 1)
        guard let table = decorations.shownTable(at: NSRange(location: end, length: 0)), NSMaxRange(table.range) == end else { return nil }
        let eol = lineEnding.sequence, below = line + 1 < lineIndex.lineCount && !isBlank(line + 1)
        return (TextEdit(NSRange(location: content.location, length: 0), eol),
                below ? TextEdit(NSRange(location: NSMaxRange(content), length: 0), eol) : nil)
    }

    /// True: `s` was typed there together with the empty lines, as one step of Undo. Only spaces in its first line leave the
    /// line blank, and nothing is added yet.
    func typeUnderTable(_ s: String, at caret: NSRange) -> Bool {
        guard let first = s.unicodeScalars.first(where: { $0 != " " && $0 != "\t" }), first != "\n", first != "\r",
              let (above, below) = breaksUnderTable(at: caret) else { return false }
        var edits = [above]
        func add(_ e: TextEdit) {
            // Two edits at one place have no order.
            if e.range == edits[edits.count - 1].range { edits[edits.count - 1].replacement += e.replacement } else { edits.append(e) }
        }
        add(TextEdit(caret, s))
        if let below { add(below) }
        apply(edits, selection: [NSRange(location: caret.location + above.delta + s.utf16.count, length: 0)], actionName: L("Ввод", "Typing"))
        return true
    }

    // MARK: Commands

    /// nil: the cursor is not in a cell, or the command is not one of those that change the text around it.
    func allowsInCell(_ action: Selector?) -> Bool? {
        guard let cell = tableCell, let action else { return nil }
        switch action {
        case #selector(duplicateLine(_:)), #selector(makeUpperCase(_:)), #selector(makeLowerCase(_:)), #selector(makeTitleCase(_:)), #selector(invertCase(_:)),
             #selector(transformText(_:)):
            return isEditable && selectionInCell?.length ?? 0 > 0
        case #selector(deleteLine(_:)): return isEditable && !cell.isInHeader
        case #selector(moveLineUp(_:)), #selector(moveLineDown(_:)), #selector(indentLines(_:)), #selector(outdentLines(_:)),
             #selector(formatJSON(_:)), #selector(compactJSON(_:)), #selector(validateJSON(_:)), #selector(fixTextEncoding(_:)):
            return false
        default: return nil
        }
    }

    /// For the methods themselves: a command also comes from a plugin or a shortcut, past the menu. True: it is not to run.
    func isRefusedInCell(_ action: Selector) -> Bool {
        guard allowsInCell(action) == false else { return false }
        NSSound.beep()
        return true
    }

    func deleteTableRow() { if let cell = tableCell { act(.deleteRow, on: cell) } }

    // MARK: Undo

    /// Registered ahead of the first text of a missing cell, so on redo it runs before the text is back. After the text it
    /// would end the step of Undo, and the next letters would be another one.
    private func keepForRedo(_ cell: HistoryCell) {
        undoManager?.registerUndo(withTarget: self) { view in
            if view.undoManager?.isRedoing == true { view.decorations?.redoneCell = cell }
            view.keepForRedo(cell)
        }
    }

    /// Typing brings no selection back when it is undone. The caret goes to the cell where the text changed (FR-W20).
    /// The first text of a missing cell brings the `|` around it, and there is no grid until the next layer: `cell` is known.
    func returnToCell(changed range: NSRange, known cell: HistoryCell?) {
        if let cell {
            decorations?.choose(row: cell.row, column: cell.column)
        } else {
            guard let table = decorations?.shownTable(at: range), table.range.location <= range.location, NSMaxRange(range) <= NSMaxRange(table.range),
                  table.grid.cell(at: NSRange(location: range.location - table.range.location, length: range.length), in: text, at: table.range.location) != nil else { return }
        }
        setSelectedRange(NSRange(location: NSMaxRange(range) - (cell?.tail ?? 0), length: 0))
        // Missing cells are all at one place of the text: another one, and the same selection.
        if cell != nil { decorations?.selectionChanged() }
        scrollRangeToVisible(selectedRange())
    }
}
