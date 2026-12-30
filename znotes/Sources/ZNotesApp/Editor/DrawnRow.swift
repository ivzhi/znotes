import AppKit

/// One row of text as it was drawn: a wrapped paragraph has several.
struct DrawnRow {
    /// UTF-16 range in the document (with the line break).
    var range: NSRange
    /// Range of its paragraph, or of the piece of a very long line that TextKit lays out as one.
    var paragraph: NSRange
    /// In the text view's coordinates.
    let minY: CGFloat
    let height: CGFloat
    /// What plugins add to its paragraph.
    var look: ParagraphLook?

    var maxY: CGFloat { minY + height }
    /// Of its paragraph.
    var isFirst: Bool { range.location == paragraph.location }
    var isLast: Bool { NSMaxRange(range) >= NSMaxRange(paragraph) }

    /// With the room its paragraph has below it.
    var bottom: CGFloat { maxY + (isLast ? look?.below ?? 0 : 0) }

    /// The same row after an edit elsewhere; nil when the edit replaced its start.
    func moved(byEdit edited: NSRange, changeInLength delta: Int) -> DrawnRow? {
        let oldEnd = NSMaxRange(edited) - delta
        guard range.location <= edited.location || range.location >= oldEnd else { return nil }
        var row = self
        row.range = range.shifted(byEdit: edited, changeInLength: delta)
        row.paragraph = paragraph.shifted(byEdit: edited, changeInLength: delta)
        return row
    }

    /// Rows of the paragraphs TextKit drew in its last viewport layout. Call it right after that layout.
    static func rows(of view: NSTextView) -> [DrawnRow] {
        guard let manager = view.textLayoutManager, let content = manager.textContentManager,
              let viewport = manager.textViewportLayoutController.viewportRange else { return [] }
        let origin = view.textContainerOrigin.y
        var rows: [DrawnRow] = []
        manager.enumerateTextLayoutFragments(from: viewport.location, options: []) { fragment in
            let range = fragment.rangeInElement
            // An empty text has an empty viewport and one paragraph. A paragraph without rows is not laid out: from there
            // on the text was not drawn, and going further would create paragraphs up to the end of the file.
            guard range.location.compare(viewport.endLocation) == .orderedAscending || range.isEmpty,
                  !fragment.textLineFragments.isEmpty else { return false }
            let start = content.offset(from: content.documentRange.location, to: range.location)
            let paragraph = NSRange(location: start, length: content.offset(from: range.location, to: range.endLocation))
            let top = origin + fragment.layoutFragmentFrame.minY
            let look = (fragment.textElement as? ColoredParagraph)?.look
            for line in fragment.textLineFragments {
                // The empty row after the last line break is not a part of that line for the reader.
                let look = line.characterRange.length > 0 ? look : nil
                rows.append(DrawnRow(range: NSRange(location: start + line.characterRange.location, length: line.characterRange.length), paragraph: paragraph,
                                     minY: top + line.typographicBounds.minY, height: line.typographicBounds.height, look: look))
            }
            return true
        }
        return rows
    }
}
