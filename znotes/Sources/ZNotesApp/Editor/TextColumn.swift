import AppKit
import CSoftText
import ZNotesCore

/// The column formatted text stands in when its width is limited (`limitMarkdownWidth`), in the coordinates of the text view.
///
/// The text container stays one rectangle: the column and a reserve on both sides of it. Ordinary paragraphs are kept in the
/// column by the indents of their style, which are the reserve and so do not depend on the width of the window. A wide block
/// has smaller indents and takes a part of the reserve. The container goes far beyond the edges of the window: a click there
/// is a click next to the text.
struct TextColumn: Equatable {
    enum Limit: Equatable {
        case points(CGFloat)
        /// Of the text area, with the line numbers.
        case fraction(CGFloat)
    }

    /// Left edge of the text.
    var x: CGFloat
    var width: CGFloat
    /// Room on each side of the column inside the container.
    var reserve: CGFloat
    /// Where a wide block may be at most: between the margins, right of the line numbers.
    var left: CGFloat
    var room: CGFloat
    /// Between the text and the edges of the window.
    var margin: CGFloat

    init(_ limit: Limit, area: CGFloat, numbers: CGFloat, textMargin: Int, reserve: CGFloat) {
        margin = AppSettings.effectiveTextMargin(textMargin, width: area - numbers)
        left = numbers + margin
        room = max(1, area - numbers - 2 * margin)
        let wanted: CGFloat = switch limit { case .points(let w): w; case .fraction(let f): (f * area).rounded() }
        width = min(max(CGFloat(AppSettings.narrowestText), wanted), room)
        x = max(left, ((area - width) / 2).rounded(.down))
        self.reserve = reserve
    }

    /// Left edge of the container.
    var origin: CGFloat { x - reserve }
    var containerWidth: CGFloat { width + 2 * reserve }

    /// The place of a block that needs `wanted` points: in the middle, between the margins. A block that is not wider than
    /// the column is in the column.
    func place(ofBlock wanted: CGFloat) -> Wide? {
        let width = min(ceil(wanted), room)
        guard width > self.width else { return nil }
        // Counted from the column: in a wider window it stays the same.
        let middle = ((self.width - width) / 2).rounded()
        return Wide(shift: min(max(left - x, middle), left + room - width - x), width: width)
    }

    /// A paragraph that is wider than the column.
    struct Wide: Equatable {
        /// Of its left edge from that of the column.
        var shift: CGFloat
        var width: CGFloat
    }

    /// The reserve is a number of whole tabs: the tab stops are where they are without a column. Enough for a block as wide as
    /// any screen.
    static func reserve(tab: CGFloat) -> CGFloat { tab > 0 ? (widest / tab).rounded(.up) * tab : widest }
    /// No block is wider.
    static let widest: CGFloat = 5_000

    /// The width of `count` characters: exact in a monospaced font, in another one that of an average text in Russian and
    /// English. A little more never makes room for one more character.
    static func width(of count: Int, in font: NSFont) -> CGFloat {
        if font.isFixedPitch { return ceil(CGFloat(count) * ("0" as NSString).size(withAttributes: [.font: font]).width) }
        return ceil(CGFloat(count) * (sample as NSString).size(withAttributes: [.font: font]).width / CGFloat(sample.utf16.count))
    }

    private static let sample = "Заметка — это короткий текст, который пишут для себя: список дел, мысль или цитата из книги. "
        + "A note is a short text that people write for themselves: a list of things to do, an idea or a quote from a book. "
}

/// Widths of lines of code in one font. Typesetting thousands of lines on every key would take too long, and nearly every
/// character has a width of its own that does not depend on the others.
final class LineMeasure {
    private let font: NSFont
    private let tab: CGFloat
    /// For the tests: how many lines were typeset.
    private(set) var typesetLines = 0
    /// By UTF-16 unit; NaN: not asked for yet, negative: the character needs typesetting.
    private var advances = [CGFloat](repeating: .nan, count: 0x3000)
    /// Typeset lines of the range measured last, by the hash of their text: after a key only the changed one is typeset.
    private var typeset: [UInt64: CGFloat] = [:]

    init(font: NSFont, tab: CGFloat) {
        self.font = font
        self.tab = tab
    }

    /// The width of the longest line of `range`; it stops at `enough`.
    func widest(in text: NSString, _ range: NSRange, enough: CGFloat) -> CGFloat {
        var widest: CGFloat = 0, x: CGFloat = 0, lineStart = range.location, isPlain = true, hash = Self.emptyHash
        var used: [UInt64: CGFloat] = [:]
        defer { typeset = used }
        var buffer = [unichar](repeating: 0, count: 4_096)
        func endLine(at end: Int) {
            if !isPlain {
                x = used[hash] ?? typeset[hash] ?? typeset(text.substring(with: NSRange(location: lineStart, length: end - lineStart)), enough: enough)
                used[hash] = x
            }
            widest = max(widest, x)
            (x, isPlain, hash) = (0, true, Self.emptyHash)
        }
        var at = range.location
        while at < NSMaxRange(range), widest < enough {
            let count = min(buffer.count, NSMaxRange(range) - at)
            text.getCharacters(&buffer, range: NSRange(location: at, length: count))
            for i in 0..<count {
                let c = buffer[i]
                if c == 0x0A || c == 0x0D {
                    endLine(at: at + i)
                    lineStart = at + i + 1
                    continue
                }
                hash = (hash ^ UInt64(c)) &* 0x100_0000_01B3
                if c == 0x09 {
                    x = nextTab(after: x)
                } else {
                    let advance = advance(of: c)
                    if advance < 0 { isPlain = false } else { x += advance }
                    // Long enough already, whatever the rest is.
                    if x >= enough { return enough }
                }
            }
            at += count
        }
        endLine(at: NSMaxRange(range))
        return min(widest, enough)
    }

    /// FNV-1a.
    private static let emptyHash: UInt64 = 0xCBF2_9CE4_8422_2325

    private func nextTab(after x: CGFloat) -> CGFloat { tab > 0 ? ((x / tab + 0.001).rounded(.down) + 1) * tab : x }

    private func advance(of c: unichar) -> CGFloat {
        guard c < advances.count, !(0x0300..<0x0370).contains(c), !(0x0590..<0x1100).contains(c), c < 0x200B || c > 0x206F else { return -1 }
        let known = advances[Int(c)]
        if !known.isNaN { return known }
        var character = c, glyph = CGGlyph(), size = CGSize.zero
        let found = CTFontGetGlyphsForCharacters(font, &character, &glyph, 1)
        if found { CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &size, 1) }
        let new = found ? size.width : -1
        advances[Int(c)] = new
        return new
    }

    private func typeset(_ line: String, enough: CGFloat) -> CGFloat {
        typesetLines += 1
        var x: CGFloat = 0
        for (i, part) in line.components(separatedBy: "\t").enumerated() {
            if i > 0 { x = nextTab(after: x) }
            if x >= enough { return enough }
            let typeset = CTLineCreateWithAttributedString(NSAttributedString(string: part, attributes: [.font: font]))
            x += CTLineGetTypographicBounds(typeset, nil, nil, nil)
        }
        return x
    }
}
