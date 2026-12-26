import AppKit
import ZNotesCore

extension ZTextView {
    /// A command that changes more characters than this is computed in the background and can be cancelled.
    static let listBackgroundThreshold = 1_000_000

    /// Runs a list command on every line touched by the selection, the block or the carets (FR-21).
    /// Returns the background task when the command was large enough to need one.
    ///
    /// With `target` it works on the lines of that range (plugins): the selection and the scroll position stay.
    @discardableResult
    func performListCommand(_ command: ListCommand, target: NSRange? = nil) -> Task<Void, Never>? {
        if target != nil { finishComposition() }
        let isInTable = target.map { decorations?.shownTable(at: $0) != nil } ?? isInTableCell
        guard isEditable, !hasMarkedText(), !isInTable else {
            if target == nil { NSSound.beep() }
            return nil
        }
        // One check box, however long its line is: never in the background.
        if let target, command == .toggleDone, target.length > 0,
           let box = ListEditing(text: text, lines: lineIndex).checkbox(at: target.location), box.contains(target) {
            toggle(box)
            return nil
        }
        let block = target == nil ? self.block : nil
        let ranges = target.map { [$0] } ?? allSelectionRanges
        let targets: [Int]
        if let block {
            targets = Array(block.lines.clamped(to: 0...(lineIndex.lineCount - 1)))
        } else {
            let operations = LineOperations(text: text, lines: lineIndex)
            var touched = IndexSet()
            for r in ranges {
                let span = operations.lineSpan(r)
                touched.insert(integersIn: span.lowerBound...span.upperBound)
            }
            targets = Array(touched)
        }
        let name = Self.listActionName(command)

        let editing = ListEditing(text: text, lines: lineIndex)
        let extent = editing.extent(of: command, targets: targets)
        let length = lineIndex.contentEnd(ofLine: extent.upperBound) - lineIndex.start(ofLine: extent.lowerBound)
        guard length > Self.listBackgroundThreshold else {
            // Only a cancelled task throws, and this is the main thread.
            if let change = try? editing.apply(command, targets: targets) {
                if target == nil { finishListCommand(change, block: block, ranges: ranges, actionName: name) }
                else if let edit = change.edit { replace(edit, actionName: name, moved: change.map) }
            }
            return nil
        }
        guard let document = (delegate as? EditorController)?.document else { return nil }
        return TextCommandRunner.shared(for: document).run(
            work: { snapshot in
                // A copy in UTF-16: reading a bridged string by character is slow.
                let units = Array(snapshot.utf16)
                let text = NSString(characters: units, length: units.count)
                return try ListEditing(text: text, lines: LineIndex(text)).apply(command, targets: targets)
            },
            failure: { $0.localizedDescription },
            completion: { view, change in
                if target == nil { view.finishListCommand(change, block: block, ranges: ranges, actionName: name) }
                else if let edit = change.edit { view.replace(edit, actionName: name, moved: change.map) }
            })
    }

    // MARK: Typing

    /// The rules of lists. Nil where they do not act: in a tab with code and while an input method composes.
    private var listRules: ListEditing? {
        guard isEditable, options.language == nil, !hasMarkedText() else { return nil }
        return ListEditing(text: text, lines: lineIndex)
    }

    /// Runs a rule for a key or a command on lines at once, whatever the size of the list. False when no rule applies, as
    /// with a block or several carets: the key does what it does elsewhere.
    func typeInList(_ rule: (ListEditing) -> ListTyping?, actionName: String) -> Bool {
        guard !hasMultiSelection, let typing = listRules.flatMap(rule) else { return false }
        // A key that is handled but changes nothing, like Tab on the first item.
        if let edit = typing.edit { apply([edit], selection: [typing.selection], actionName: actionName) }
        return true
    }

    /// Enter and ⇧Enter in an item.
    func continueList(_ sel: NSRange) -> Bool {
        let ending = autoIndent.lineEnding, name = L("Ввод", "Typing")
        if keyModifiers().contains(.shift) {
            return typeInList({ $0.softNewline(replacing: sel, lineEnding: ending) }, actionName: name)
        }
        return options.continueLists && typeInList({ $0.newline(replacing: sel, lineEnding: ending) }, actionName: name)
    }

    /// A command on lines that also changes numbers or indents of a list. False when the plain command is enough.
    func performInList(_ command: ListLineCommand, actionName: String) -> Bool {
        typeInList({ $0.perform(command, on: selectedRange(), lineEnding: lineOps.lineEnding) }, actionName: actionName)
    }

    // MARK: Check boxes

    /// The box of a checklist item under the pointer. With a block or several carets, too: a click leaves them as they are.
    private func checkbox(at point: NSPoint) -> NSRange? {
        guard let list = listRules else { return nil }
        let near = characterIndexForInsertion(at: point)
        // Right of the middle of a character the nearest place is after it.
        guard let box = list.checkbox(at: near) ?? list.checkbox(at: near - 1),
              let start = caretRect(at: box.location), let end = caretRect(at: NSMaxRange(box)) else { return nil }
        return start.union(end).contains(point) ? box : nil
    }

    /// A click on `[ ]` checks the item and a click on `[x]` unchecks it, the second one of a double click as well; the
    /// caret, the selection and the scroll position stay (FR-32). Dragging from the box selects as anywhere else.
    /// Returns when the button is released or the drag begins; true when the event is used up.
    func trackCheckbox(from event: NSEvent, at point: NSPoint) -> Bool {
        guard let box = checkbox(at: point) else { return false }
        guard isClick(event, at: point) else { return false }
        // The text may have changed while the button was down.
        guard let list = listRules, list.checkbox(at: box.location) == box else { return true }
        window?.makeFirstResponder(self)
        toggle(box)
        return true
    }

    /// A check box drawn in place of the text: the plugin that put it there hears of the click and changes the text itself.
    func trackWidget(from event: NSEvent, at point: NSPoint) -> Bool {
        guard let widget = decorations?.widget(at: point), widget.kind == .checkbox else { return false }
        guard isClick(event, at: point) else { return false }
        // The layer may have changed while the button was down.
        guard let now = decorations?.widget(at: point), now.id == widget.id else { return true }
        window?.makeFirstResponder(self)
        decorations?.used(now)
        return true
    }

    /// Waits until the button is released, or until the pointer moves away: then it is a drag.
    private func isClick(_ event: NSEvent, at point: NSPoint) -> Bool {
        guard let window else { return false }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            let moved = convert(next.locationInWindow, from: nil)
            if hypot(moved.x - point.x, moved.y - point.y) > 3 {
                // The system starts from the first event and has to see this one, too.
                window.postEvent(next, atStart: true)
                return false
            }
        }
        return true
    }

    private func toggle(_ box: NSRange) {
        let mark = NSRange(location: box.location + 1, length: 1)
        replaceInPlace(TextEdit(mark, text.character(at: mark.location) == 0x20 ? "x" : " "),
                       actionName: Self.listActionName(.toggleDone))
    }

    private static func listActionName(_ command: ListCommand) -> String {
        switch command {
        case .toggle(.checklist): return L("Чеклист", "Checklist")
        case .toggle(.bulleted): return L("Маркированный список", "Bulleted List")
        case .toggle(.numbered): return L("Нумерованный список", "Numbered List")
        case .toggleDone: return L("Отметить пункт", "Toggle Done")
        }
    }

    /// Applies the edit and selects the same lines again. The text is still the one the change was computed for.
    private func finishListCommand(_ change: ListChange, block: BlockSelection?, ranges: [NSRange], actionName: String) {
        guard let edit = change.edit else { NSSound.beep(); return }
        if var block {
            // The columns move with the marker of the top line.
            let top = lineIndex.contentRange(ofLine: block.lines.lowerBound)
            let delta = change.markers.prefix { $0.range.location <= NSMaxRange(top) }
                .reduce(0) { $0 + ($1.range.location >= top.location ? $1.delta : 0) }
            block.anchorColumn = max(0, block.anchorColumn + delta)
            block.headColumn = max(0, block.headColumn + delta)
            let caret = NSRange(location: change.map(selectedRange().location), length: 0)
            collapseMultiSelection()
            apply([edit], selection: [caret], actionName: actionName)
            setBlock(block)
            return
        }
        // A marker put into a line without text (FR-19): the caret goes right after it, wherever it was in the line.
        if let marker = change.markers.first(where: {
            $0.range.length == 0 && $0.range.location == lineIndex.contentEnd(ofLine: lineIndex.line(at: $0.range.location))
        }) {
            let caret = change.lineStart(marker.range.location) + (marker.replacement as NSString).length
            collapseMultiSelection()
            apply([edit], selection: [NSRange(location: caret, length: 0)], actionName: actionName)
            return
        }
        let operations = LineOperations(text: text, lines: lineIndex)
        let selections = ranges.map { r -> NSRange in
            guard r.length > 0 else { return NSRange(location: change.map(r.location), length: 0) }
            let span = operations.lineSpan(r)
            let start = change.lineStart(lineIndex.start(ofLine: span.lowerBound))
            let oldEnd = lineIndex.contentEnd(ofLine: span.upperBound)
            // With the line break when the selection had it.
            let lineBreak = NSMaxRange(r) > oldEnd ? lineIndex.ending(ofLine: span.upperBound)?.sequence.utf16.count ?? 0 : 0
            let end = change.map(oldEnd) + lineBreak
            return NSRange(location: start, length: end - start)
        }
        collapseMultiSelection()
        apply([edit], selection: [selections[0]], actionName: actionName)
        // Lines shared by several selections are selected once.
        if selections.count > 1 { setSelections([selections[0]] + MultiCursor.normalize(Array(selections.dropFirst()))) }
    }
}
