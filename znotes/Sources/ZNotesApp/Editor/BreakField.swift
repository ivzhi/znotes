import AppKit
import ZNotesCore

/// A one-line field of the find bar that can hold real line breaks. Each one is a single character for the caret and
/// deletion, drawn as the label `⏎LF`, `⏎CR` or `⏎CRLF`, and leaves the field as the same break when copied.
final class BreakField: NSTextField {
    override class var cellClass: AnyClass? {
        get { BreakFieldCell.self }
        set {}
    }

    /// The editor of this field alone; the shared one of the window would take pasted text as it is. The field keeps it,
    /// not the cell: AppKit copies cells.
    fileprivate let editor: BreakFieldEditor = {
        let editor = BreakFieldEditor(frame: .zero)
        editor.isFieldEditor = true
        return editor
    }()

    /// See `BreakFieldEditor.documentState`.
    var documentState: () -> AnyHashable? {
        get { editor.documentState }
        set { editor.documentState = newValue }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Without it the field and its editor keep plain text only, and the labels are attachments.
        allowsEditingTextAttributes = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The text of the field with the breaks as themselves. `stringValue` has only a placeholder character for each.
    var value: String {
        get { LineBreakAttachment.text(of: attributedStringValue) }
        set {
            attributedStringValue = LineBreakAttachment.string(newValue, attributes: textAttributes)
            editor.forgetChanges()
        }
    }

    /// What a search looks for. In a regular expression a break has to stay the same literal it is elsewhere.
    func pattern(regex: Bool) -> String {
        let shown = attributedStringValue
        guard regex, shown.containsAttachments else { return value }
        // With the flag `x` a regular expression skips line breaks written as they are.
        let extended = value.range(of: #"\(\?[imsuw]*x"#, options: .regularExpression) != nil
        var out = ""
        var place = ExpressionPlace(extended: extended)
        shown.enumerateAttribute(.attachment, in: NSRange(location: 0, length: shown.length)) { found, range, _ in
            guard let ending = (found as? LineBreakAttachment)?.ending else {
                let text = (shown.string as NSString).substring(with: range)
                place.read(text)
                out += text
                return
            }
            // Attachments of one kind side by side are one run.
            for i in range.location..<NSMaxRange(range) {
                var piece = ending.sequence
                // Between `\Q` and `\E` everything is literal as it is: an escape or a group would be searched as text.
                if !place.isQuoted {
                    // `\` before a break would escape the first character of what is written for it.
                    if place.isEscaped { out.removeLast() }
                    if extended { piece = ending.sequence.utf16.map { String(format: "\\x{%02X}", $0) }.joined() }
                    // `+` after a CRLF is for the pair, not for its LF. Inside `[…]` there are no groups.
                    let next = i + 1 < shown.length ? (shown.string as NSString).substring(with: NSRange(location: i + 1, length: 1)) : ""
                    if ending == .crlf, !place.isInClass, extended || ["?", "*", "+", "{"].contains(next) { piece = "(?:" + piece + ")" }
                }
                place.readBreak()
                out += piece
            }
        }
        return out
    }

    private var textAttributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byClipping
        return [.font: font ?? .systemFont(ofSize: 12), .foregroundColor: textColor ?? .textColor, .paragraphStyle: paragraph]
    }
}

/// Where in a regular expression its text has got to, as far as it matters for what may stand for a line break.
private struct ExpressionPlace {
    /// The flag `x`: `#` starts a comment, where brackets mean nothing.
    let extended: Bool
    private(set) var isEscaped = false
    private(set) var isQuoted = false
    var isInClass: Bool { depth > 0 }
    private var depth = 0
    /// 2 right after `[`, 1 after `[^`: a `]` there is one of the characters of the class.
    private var opening = 0
    private var isComment = false

    /// Written out: with private properties the synthesized one is private for some compilers.
    init(extended: Bool) { self.extended = extended }

    mutating func read(_ text: String) {
        for c in text.unicodeScalars {
            if isQuoted {
                if isEscaped, c == "E" { isQuoted = false }
                isEscaped = isQuoted && c == "\\"
                continue
            }
            if isComment {
                isComment = c != "\n" && c != "\r"
                continue
            }
            let opened = opening
            opening = 0
            if isEscaped {
                isEscaped = false
                isQuoted = c == "Q"
            } else if c == "\\" {
                isEscaped = true
            } else if c == "[" {
                depth += 1
                opening = 2
            } else if c == "^", opened == 2 {
                opening = 1
            } else if c == "]", depth > 0, opened == 0 {
                depth -= 1
            } else if c == "#", extended, depth == 0 {
                isComment = true
            }
        }
    }

    /// A break was written in its place: it takes an escape before it and is a character of a class.
    mutating func readBreak() {
        if !isQuoted { isEscaped = false }
        opening = 0
    }
}

/// The label of one line break in a `BreakField`.
final class LineBreakAttachment: NSTextAttachment {
    let ending: LineEnding

    init(_ ending: LineEnding, font: NSFont) {
        self.ending = ending
        super.init(data: nil, ofType: nil)
        let label = "⏎" + ending.displayName
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: max(9, font.pointSize - 3), weight: .medium), .foregroundColor: NSColor.labelColor,
        ]
        let textSize = (label as NSString).size(withAttributes: attributes)
        let size = NSSize(width: textSize.width.rounded(.up) + 6, height: (font.ascender - font.descender).rounded(.up))
        // Drawn when shown: the colors follow the light or dark appearance.
        let picture = NSImage(size: size, flipped: false) { rect in
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 0), xRadius: 3, yRadius: 3).fill()
            (label as NSString).draw(at: NSPoint(x: 3, y: (rect.height - textSize.height) / 2), withAttributes: attributes)
            return true
        }
        picture.accessibilityDescription = Self.spoken(ending)
        image = picture
        bounds = NSRect(x: 0, y: font.descender, width: size.width, height: size.height)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// What VoiceOver says for the label.
    static func spoken(_ ending: LineEnding) -> String {
        L("перевод строки \(ending.displayName)", "\(ending.displayName) line break",
          note: "VoiceOver: a line break in the search or replacement field")
    }

    /// `text` with a label in place of each line break.
    static func string(_ text: String, attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let font = attributes[.font] as? NSFont ?? .systemFont(ofSize: 12)
        let all = text as NSString
        var start = 0, i = 0
        func flush() {
            out.append(NSAttributedString(string: all.substring(with: NSRange(location: start, length: i - start)), attributes: attributes))
        }
        while i < all.length {
            let c = all.character(at: i)
            guard c == 0x0A || c == 0x0D else { i += 1; continue }
            let pair = c == 0x0D && i + 1 < all.length && all.character(at: i + 1) == 0x0A
            flush()
            let label = NSMutableAttributedString(attachment: LineBreakAttachment(pair ? .crlf : c == 0x0D ? .cr : .lf, font: font))
            label.addAttributes(attributes, range: NSRange(location: 0, length: label.length))
            out.append(label)
            i += pair ? 2 : 1
            start = i
        }
        flush()
        return out
    }

    /// The reverse of `string(_:attributes:)`.
    static func text(of shown: NSAttributedString) -> String { replacingLabels(in: shown) { $0.sequence } }

    static func spokenText(of shown: NSAttributedString) -> String { replacingLabels(in: shown) { " " + spoken($0) + " " } }

    private static func replacingLabels(in shown: NSAttributedString, with replacement: (LineEnding) -> String) -> String {
        var out = ""
        shown.enumerateAttribute(.attachment, in: NSRange(location: 0, length: shown.length)) { found, range, _ in
            if let ending = (found as? LineBreakAttachment)?.ending {
                out += String(repeating: replacement(ending), count: range.length)
            } else {
                out += (shown.string as NSString).substring(with: range)
            }
        }
        return out
    }
}

final class BreakFieldCell: NSTextFieldCell {
    override func fieldEditor(for controlView: NSView) -> NSTextView? { (controlView as? BreakField)?.editor }

    override func accessibilityValue() -> Any? {
        attributedStringValue.containsAttachments ? LineBreakAttachment.spokenText(of: attributedStringValue) : super.accessibilityValue()
    }
}

final class BreakFieldEditor: PlainTextView {
    /// Clipboard used by copy/cut/paste (tests use a private pasteboard).
    var pasteboard = NSPasteboard.general
    /// Undo of the field's own changes: the window hands out the undo manager of the document.
    private let history = UndoManager()
    /// What tells one state of the document from another; the field's changes are the latest ones while it is the same.
    var documentState: () -> AnyHashable? = { nil }
    private var stateAtChange: AnyHashable?

    override var undoManager: UndoManager? { history }

    override func didChangeText() {
        super.didChangeText()
        stateAtChange = documentState()
    }

    func forgetChanges() { history.removeAllActions() }

    /// ⌘Z takes back what was done last: in the field, or in the document after “Replace All” and when nothing was
    /// done in the field.
    private var undoTarget: UndoManager? {
        if documentState() != stateAtChange { forgetChanges() }
        return history.canUndo || history.canRedo ? history : window?.undoManager
    }

    @objc func undo(_ sender: Any?) {
        if let target = undoTarget, target.canUndo { target.undo() }
    }

    @objc func redo(_ sender: Any?) {
        if let target = undoTarget, target.canRedo { target.redo() }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(undo(_:)) { return undoTarget?.canUndo == true }
        if item.action == #selector(redo(_:)) { return undoTarget?.canRedo == true }
        return super.validateUserInterfaceItem(item)
    }

    // MARK: In

    /// Typing, dictation and the like: a break that arrives this way gets its label too.
    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard let text = string as? String, TextCodec.hasLineBreak(text) else {
            return super.insertText(string, replacementRange: replacementRange)
        }
        var attributes = typingAttributes
        attributes[.attachment] = nil
        super.insertText(LineBreakAttachment.string(text, attributes: attributes), replacementRange: replacementRange)
        typingAttributes = attributes
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    /// Pasted, dropped and service text. The breaks stay as they are, whatever the current line ending of the tab.
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard let text = pboard.string(forType: .string) else { return false }
        insertText(text, replacementRange: rangeForUserTextChange)
        return true
    }

    override func paste(_ sender: Any?) { _ = readSelection(from: pasteboard, type: .string) }
    override func pasteAsPlainText(_ sender: Any?) { paste(sender) }
    override func pasteAsRichText(_ sender: Any?) { paste(sender) }

    // MARK: Out

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string, .znotesText] }

    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let storage = textStorage, selectedRange().length > 0 else { return false }
        pboard.declareTypes([.string, .znotesText], owner: nil)
        pboard.setString(LineBreakAttachment.text(of: storage.attributedSubstring(from: selectedRange())), forType: .string)
        // Copied inside znotes: the editor takes the breaks as they are.
        pboard.setString("1", forType: .znotesText)
        return true
    }

    override func copy(_ sender: Any?) {
        guard selectedRange().length > 0 else { return }
        pasteboard.clearContents()
        _ = writeSelection(to: pasteboard, types: writablePasteboardTypes)
    }

    override func cut(_ sender: Any?) {
        guard selectedRange().length > 0 else { return }
        copy(sender)
        insertText("", replacementRange: selectedRange())
    }

    // MARK: VoiceOver

    override func accessibilityValue() -> String? {
        guard let storage = textStorage, storage.containsAttachments else { return super.accessibilityValue() }
        return LineBreakAttachment.spokenText(of: storage)
    }

    override func accessibilityString(for range: NSRange) -> String? {
        guard let storage = textStorage, NSMaxRange(range) <= storage.length else { return super.accessibilityString(for: range) }
        return LineBreakAttachment.spokenText(of: storage.attributedSubstring(from: range))
    }
}
