import AppKit
import CSoftText

/// A one-line `NSTextField` for pasted text of any shape. TextKit lays out and draws a very long composed character for
/// seconds, so the field has an editor of its own that gets it in pieces (see `PlainTextView.containerInPieces`), and
/// measures and draws only the start of a long value. `stringValue` stays exactly the text.
final class PieceField: NSTextField {
    override class var cellClass: AnyClass? {
        get { PieceFieldCell.self }
        set {}
    }

    /// The field keeps it, not the cell: AppKit copies cells.
    fileprivate let editor = PieceFieldEditor.make()

    /// The editing is ending: the cell takes the value whatever its length.
    private var isEnding = false

    /// Whether the editor has a long value that the cell must not get. While it is edited, the cell draws the field in
    /// whatever way it had before, and newer systems would measure the whole value in it at every layout.
    private var isLongInEditor: Bool {
        !isEnding && currentEditor() === editor && (editor.textStorage?.length ?? 0) > PieceFieldCell.shown
    }

    override var stringValue: String {
        get { isLongInEditor ? editor.string : super.stringValue }
        set {
            super.stringValue = newValue
            chooseCell()
        }
    }

    /// AppKit moves the text of the editor into the cell here.
    override func validateEditing() {
        if !isLongInEditor { super.validateEditing() }
    }

    /// Editing starts here, also again after ↩, with no end of editing in between.
    override func selectText(_ sender: Any?) {
        chooseCell()
        super.selectText(sender)
    }

    override func textDidEndEditing(_ notification: Notification) {
        isEnding = true
        super.textDidEndEditing(notification)
        isEnding = false
        chooseCell()
        // As with the shared editor of the window, the history does not outlive the editing.
        if currentEditor() !== editor { editor.history.removeAllActions() }
    }

    /// Newer systems draw a text field in a way of their own unless its cell draws itself, and that way measures the
    /// whole value. A cell that draws itself loses a little of the look, so only a long value gets one. AppKit chooses
    /// the way when the field gets its cell.
    private func chooseCell() {
        guard currentEditor() == nil, let old = cell as? PieceFieldCell else { return }
        let wanted: PieceFieldCell.Type = old.isLong ? LongPieceFieldCell.self : PieceFieldCell.self
        guard type(of: old) != wanted, let new = old.copy() as? PieceFieldCell else { return }
        object_setClass(new, wanted)
        let label = accessibilityLabel()
        cell = new
        setAccessibilityLabel(label)
    }
}

class PieceFieldCell: NSTextFieldCell {
    /// More than any field can show.
    fileprivate static let shown = 1000

    override func fieldEditor(for controlView: NSView) -> NSTextView? { (controlView as? PieceField)?.editor }

    // Newer systems measure the whole value to place the editor.
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        start()?.drawingRect(forBounds: rect) ?? super.drawingRect(forBounds: rect)
    }

    override var cellSize: NSSize { start()?.cellSize ?? super.cellSize }

    override func cellSize(forBounds rect: NSRect) -> NSSize {
        start()?.cellSize(forBounds: rect) ?? super.cellSize(forBounds: rect)
    }

    override func expansionFrame(withFrame cellFrame: NSRect, in view: NSView) -> NSRect {
        start() == nil ? super.expansionFrame(withFrame: cellFrame, in: view) : .zero
    }

    fileprivate var isLong: Bool { (stringValue as NSString).length > Self.shown }

    /// A copy of the cell with the start of a long value, which looks the same; nil when the value is short.
    fileprivate func start() -> NSTextFieldCell? {
        guard isLong, let copy = copy() as? NSTextFieldCell else { return nil }
        let text = stringValue as NSString
        var length = Self.shown
        if CFStringIsSurrogateHighCharacter(text.character(at: length - 1)) { length -= 1 }
        copy.stringValue = text.substring(to: length)
        return copy
    }
}

/// Adds no storage: `PieceField` changes the class of a copy of its cell to this one and back.
final class LongPieceFieldCell: PieceFieldCell {
    // Newer systems measure the whole value to draw the cell.
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        guard let start = start() else { return super.draw(withFrame: cellFrame, in: controlView) }
        if (controlView as? NSControl)?.currentEditor() != nil { // the editor shows the text
            start.stringValue = ""
            start.placeholderString = nil
        }
        start.draw(withFrame: cellFrame, in: controlView)
    }
}

final class PieceFieldEditor: PlainTextView {
    let history = UndoManager()

    override var undoManager: UndoManager? { history }

    static func make() -> PieceFieldEditor {
        let editor = PieceFieldEditor(frame: .zero, textContainer: PlainTextView.containerInPieces())
        editor.isFieldEditor = true
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        return editor
    }

    /// Spelling and data detection go through a long value for tenths of a second when the field is left.
    override func checkText(in range: NSRange, types: NSTextCheckingTypes, options: [NSSpellChecker.OptionKey: Any] = [:]) {
        if (textStorage?.length ?? 0) <= ZSoftLongLine { super.checkText(in: range, types: types, options: options) }
    }

    @objc func undo(_ sender: Any?) {
        if history.canUndo { history.undo() }
    }

    @objc func redo(_ sender: Any?) {
        if history.canRedo { history.redo() }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(undo(_:)) { return history.canUndo }
        if item.action == #selector(redo(_:)) { return history.canRedo }
        return super.validateUserInterfaceItem(item)
    }
}
