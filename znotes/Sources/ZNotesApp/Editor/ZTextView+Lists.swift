import AppKit
import ZNotesCore

extension ZTextView {
    /// A command that changes more characters than this is computed in the background and can be cancelled.
    static let listBackgroundThreshold = 1_000_000

    /// Runs a list command on every line touched by the selection, the block or the carets (FR-21).
    /// Returns the background task when the command was large enough to need one.
    @discardableResult
    func performListCommand(_ command: ListCommand) -> Task<Void, Never>? {
        guard isEditable, !hasMarkedText() else { NSSound.beep(); return nil }
        let block = self.block
        let ranges = allSelectionRanges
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
                finishListCommand(change, block: block, ranges: ranges, actionName: name)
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
                view.finishListCommand(change, block: block, ranges: ranges, actionName: name)
            })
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
            let delta = change.markers.first { $0.range.location >= top.location && $0.range.location <= NSMaxRange(top) }?.delta ?? 0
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
            let end = change.map(oldEnd) + (NSMaxRange(r) > oldEnd ? 1 : 0)
            return NSRange(location: start, length: end - start)
        }
        collapseMultiSelection()
        apply([edit], selection: [selections[0]], actionName: actionName)
        // Lines shared by several selections are selected once.
        if selections.count > 1 { setSelections([selections[0]] + MultiCursor.normalize(Array(selections.dropFirst()))) }
    }
}
