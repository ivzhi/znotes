import AppKit
import CSoftText
import ZNotesCore

/// The fields of a snippet that was just put into a text: Tab and ⇧Tab go from one to another, Esc leaves them.
///
/// A field grows and shrinks with what is typed into it. Any change of the text outside of the current field ends the
/// session, and so does a key with the caret elsewhere.
@MainActor
final class SnippetSession {
    private unowned let view: ZTextView
    private var fields: [NSRange]
    private var end: Int
    private(set) var index = 0
    private var observer: NSObjectProtocol?

    /// Puts `snippet` in place of `range` (the typed abbreviation) as one step of Undo and selects its first field.
    /// In a cell of a table the snippet is of one line.
    static func insert(_ snippet: Snippet, replacing range: NSRange, typed: String, in view: ZTextView) {
        let text = view.text
        let lineStart = view.lineIndex.start(ofLine: view.lineIndex.line(at: range.location))
        var blank = lineStart
        while blank < range.location, text.character(at: blank) == 0x20 || text.character(at: blank) == 0x09 { blank += 1 }
        let capitals = view.options.language?.ignoresCase == true
            && typed.contains(where: \.isUppercase) && !typed.contains(where: \.isLowercase)
        var expansion = snippet.expand(indent: text.substring(with: NSRange(location: lineStart, length: blank - lineStart)),
                                       unit: view.options.indent.unit, lineEnding: view.lineEnding.sequence, uppercase: capitals)
        view.snippet = nil
        let isInCell = view.isInTableCell, actionName = L("Заготовка", "Snippet", context: "undo")
        var start = range.location
        if isInCell {
            expansion = expansion.inTableCell()
            // By the rules of the cell, which may also add a `|` before it.
            guard view.changeCell(range, to: expansion.text, actionName: actionName) else { return }
            start = view.selectedRange().location - expansion.text.utf16.count
        }
        let fields = expansion.fields.map { NSRange(location: start + $0.location, length: $0.length) }
        let end = start + expansion.end
        let selection = fields.first ?? NSRange(location: end, length: 0)
        if isInCell {
            view.setSelectedRange(selection)
        } else {
            guard view.apply([TextEdit(range, expansion.text)], selection: [selection], actionName: actionName) else { return }
        }
        if !fields.isEmpty { view.snippet = SnippetSession(view: view, fields: fields, end: end) }
    }

    private init(view: ZTextView, fields: [NSRange], end: Int) {
        self.view = view
        self.fields = fields
        self.end = end
        observer = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                                          object: view.textStorage, queue: nil) { [weak self] note in
            MainActor.assumeIsolated {
                guard let storage = note.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
                let range = (storage as? ZSoftTextStorage)?.editedCharacterRange ?? storage.editedRange
                self?.edited(range, changeInLength: storage.changeInLength)
            }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// `range` of the new text replaced `range.length - delta` characters.
    private func edited(_ range: NSRange, changeInLength delta: Int) {
        let field = fields[index]
        let oldEnd = NSMaxRange(range) - delta
        guard range.location >= field.location, oldEnd <= NSMaxRange(field) else { view.snippet = nil; return }
        for i in fields.indices where i != index && fields[i].location >= NSMaxRange(field) { fields[i].location += delta }
        if end >= NSMaxRange(field) { end += delta }
        fields[index].length += delta
    }

    /// False when the key is not for the fields.
    func handle(_ selector: Selector) -> Bool {
        let field = fields[index], selection = view.selectedRange()
        guard !view.hasMarkedText(), !view.hasMultiSelection,
              selection.location >= field.location, NSMaxRange(selection) <= NSMaxRange(field) else {
            if !view.hasMarkedText() { view.snippet = nil }
            return false
        }
        switch selector {
        case #selector(NSResponder.insertTab(_:)):
            if index + 1 < fields.count {
                select(index + 1)
            } else {
                view.snippet = nil
                show(NSRange(location: end, length: 0))
            }
        case #selector(NSResponder.insertBacktab(_:)): select(max(0, index - 1))
        case #selector(NSResponder.cancelOperation(_:)): view.snippet = nil
        default: return false
        }
        return true
    }

    private func select(_ i: Int) {
        index = i
        show(fields[i])
    }

    private func show(_ range: NSRange) {
        view.setSelectedRange(range)
        view.scrollRangeToVisible(range)
    }
}
