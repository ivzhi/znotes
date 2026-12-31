import AppKit
import CSoftText

/// Text without colors of its own. The color panel sends every color also to the text the user is in, and `NSTextView`
/// takes it even when `isRichText` is off: the settings window picks colors in that panel while a document is behind it.
class PlainTextView: NSTextView {
    override func changeColor(_ sender: Any?) {}
}

extension PlainTextView {
    /// For a text of any shape: TextKit 2 gets very long lines and very long composed characters in pieces, as in the
    /// editor (see CSoftText.h). `string` stays exactly the text. Do not ask such a view for its `layoutManager`: that
    /// moves it to TextKit 1. It grows down and follows the width of its scroll view.
    static func inPieces() -> PlainTextView {
        let view = PlainTextView(frame: .zero, textContainer: containerInPieces())
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        return view
    }

    /// The container of a text view that gets its text in pieces.
    static func containerInPieces() -> NSTextContainer {
        let content = ZSoftContentStorage()
        content.textStorage = ZSoftTextStorage()
        let layout = NSTextLayoutManager()
        content.addTextLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.textContainer = container
        return container
    }
}
