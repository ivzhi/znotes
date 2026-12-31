import AppKit
import CSoftText

/// A one-line `NSTextField` for pasted text of any shape. TextKit lays out and draws a very long composed character for
/// seconds, so the field has an editor of its own that gets it in pieces (see `PlainTextView.containerInPieces`), and
/// measures and draws only the start of a long value. `stringValue` stays exactly the text.
///
/// While a long value is edited, only the editor has it: `stringValue` and `attributedStringValue` read it there, but
/// `objectValue` still gives the value from before, and `abortEditing()` goes back to that one.
class PieceField: NSTextField {
    override class var cellClass: AnyClass? {
        get { PieceFieldCell.self }
        set {}
    }

    /// The field keeps it, not the cell: AppKit copies cells.
    fileprivate(set) lazy var editor = makeEditor()

    /// For subclasses with an editor of their own.
    func makeEditor() -> PieceFieldEditor {
        let editor = PieceFieldEditor(frame: .zero, textContainer: PlainTextView.containerInPieces())
        editor.becomeFieldEditor(richText: false)
        return editor
    }

    /// Whether ⌘Z still takes back the changes of the field after it was left and entered again.
    var keepsHistory: Bool { false }

    /// What VoiceOver reads when it is not just the text.
    var spokenValue: String? { nil }

    /// The look of a text that comes with none, for a field that allows attributes.
    var textAttributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byClipping
        return [.font: font ?? .systemFont(ofSize: 12), .foregroundColor: textColor ?? .textColor, .paragraphStyle: paragraph]
    }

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
            if allowsEditingTextAttributes, isTooLongForCell(newValue as NSString) {
                attributedStringValue = NSAttributedString(string: newValue, attributes: textAttributes)
                return
            }
            if isTooLongForCell(newValue as NSString) {
                editor.string = newValue
                editor.selectAll(nil) // as AppKit does with a short one
            } else {
                super.stringValue = newValue
            }
            chooseCell()
        }
    }

    override var attributedStringValue: NSAttributedString {
        get {
            guard isLongInEditor, let storage = editor.textStorage else { return super.attributedStringValue }
            return storage.attributedSubstring(from: NSRange(location: 0, length: storage.length))
        }
        set {
            if isTooLongForCell(newValue.string as NSString) {
                editor.textStorage?.setAttributedString(newValue)
                editor.selectAll(nil) // as AppKit does with a short one
            } else {
                super.attributedStringValue = newValue
            }
            chooseCell()
        }
    }

    /// A long value set while the field is edited goes to the editor alone, as a typed one does.
    private func isTooLongForCell(_ text: NSString) -> Bool {
        !isEnding && currentEditor() === editor && text.length > PieceFieldCell.shown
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
        if !keepsHistory, currentEditor() !== editor { editor.history.removeAllActions() }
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

    override func accessibilityValue() -> Any? { (controlView as? PieceField)?.spokenValue ?? super.accessibilityValue() }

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
        if allowsEditingTextAttributes {
            copy.attributedStringValue = attributedStringValue.attributedSubstring(from: NSRange(location: 0, length: length))
        } else {
            copy.stringValue = text.substring(to: length)
        }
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

class PieceFieldEditor: PlainTextView {
    let history = UndoManager()

    override var undoManager: UndoManager? { history }

    /// To be called once, on a view with `PlainTextView.containerInPieces()`. `allowsUndo` is left to AppKit, which turns
    /// it on for the editing: set here, it would make AppKit drop the history every time the field is entered.
    func becomeFieldEditor(richText: Bool) {
        isFieldEditor = true
        isRichText = richText
        importsGraphics = false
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
