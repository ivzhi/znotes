import AppKit

/// Text without colors of its own. The color panel sends every color also to the text the user is in, and `NSTextView`
/// takes it even when `isRichText` is off: the settings window picks colors in that panel while a document is behind it.
class PlainTextView: NSTextView {
    override func changeColor(_ sender: Any?) {}
}
