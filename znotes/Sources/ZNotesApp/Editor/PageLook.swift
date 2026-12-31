import AppKit
import ZNotesCore
import ZNotesPlugins

/// What znotes itself draws in a formatted text the way the Markdown page does: colors, code in a line, cells of a table.
/// The numbers are those of `plugins/markdown/assets/page.css`, `PageLookTests` compare them; the room of the blocks comes
/// from the plugin (`look.rs`). Lengths are in em, except where points are named.
enum PageLook {
    /// Height of a row of text in a cell.
    static let line: CGFloat = 1.55
    /// The browser takes whole points of it. Never less than the letters need.
    static func lineHeight(_ font: NSFont) -> CGFloat { max((line * font.pointSize).rounded(.down), (font.ascender - font.descender).rounded(.up)) }
    /// Around the text of a cell.
    static let cellPadding = NSSize(width: 0.8, height: 0.3)
    /// Around code in a line, in em of the code.
    static let codePadding = NSSize(width: 0.35, height: 0.15)
    /// In points.
    static let codeRadius: CGFloat = 4

    /// The background of the page and what is drawn on it.
    struct Colors {
        var back, soft, line, mark: HexColor
    }
    static let light = Colors(back: HexColor(rgb: 0xFFFFFF), soft: HexColor(rgb: 0xF6F8FA), line: HexColor(rgb: 0xD1D9E0), mark: HexColor(rgb: 0xFFF8C5))
    static let dark = Colors(back: HexColor(rgb: 0x1E1E1E), soft: HexColor(rgb: 0x2A2A2C), line: HexColor(rgb: 0x3D444D), mark: HexColor(rgb: 0x5A4A00))

    /// The same contrast on the background of the user, whatever the theme is: a light one has the hues of the light page.
    /// Transparent, as the selection is under it.
    static func color(_ key: KeyPath<Colors, HexColor>, on background: HexColor) -> NSColor {
        let page = background.isLight ? light : dark
        let wanted = page[keyPath: key], tint = tint(of: wanted, over: page.back)
        // Still transparent where so much contrast cannot be had: a yellow mark on a yellow background.
        let opacity = tint.opacity(on: background, contrast: wanted.contrast(with: page.back), atMost: 0.5)
        return Theme.color(tint).withAlphaComponent(opacity)
    }

    /// The most transparent color that makes `color` out of `back`: of the channels that go the way of the whole color.
    private static func tint(of color: HexColor, over back: HexColor) -> HexColor {
        let isDarker = back.isLight
        let channels: [(from: Double, to: Double)] = [(back.red, color.red), (back.green, color.green), (back.blue, color.blue)].map { (Double($0), Double($1)) }
        var opacity = 0.0
        for c in channels { opacity = max(opacity, isDarker ? (c.from - c.to) / c.from : (c.to - c.from) / (255 - c.from)) }
        func byte(_ c: (from: Double, to: Double)) -> UInt32 { UInt32(min(255, max(0, c.from + (c.to - c.from) / opacity)).rounded()) }
        return HexColor(rgb: byte(channels[0]) << 16 | byte(channels[1]) << 8 | byte(channels[2]))
    }

    /// Code in a line, without the marks that are hidden.
    struct Code: Equatable {
        var font: NSFont
        /// Above the baseline of the row, in an index.
        var raise: CGFloat = 0
        /// Hidden marks beside it hold the room for the padding.
        var padsStart: Bool, padsEnd: Bool
        /// It does not go on in the paragraph before or after.
        var starts: Bool, ends: Bool

        var padding: NSSize { NSSize(width: codePadding.width * font.pointSize, height: codePadding.height * font.pointSize) }

        /// `parts`: its places in the rows together with the paddings, and the baselines.
        func fill(_ parts: [(left: CGFloat, right: CGFloat, baseline: CGFloat)], in context: CGContext) {
            guard let color = Theme.color(token: Decoration.Color.codeBackground.rawValue) else { return }
            context.saveGState()
            defer { context.restoreGState() }
            context.setFillColor(color.cgColor)
            for (i, part) in parts.enumerated() {
                let isFirst = i == 0, isLast = i == parts.count - 1
                let baseline = part.baseline - raise, top = baseline - font.ascender - padding.height, bottom = baseline - font.descender + padding.height
                let box = CGRect(x: part.left, y: top, width: part.right - part.left, height: bottom - top)
                guard box.width > 0 else { continue }
                let radius = min(codeRadius, box.width / 2, box.height / 2), path = CGMutablePath()
                path.addRoundedRect(in: box, cornerWidth: radius, cornerHeight: radius)
                // Where it goes on in another row the corners are square.
                if !(isFirst && starts) { path.addRect(CGRect(x: box.minX, y: box.minY, width: radius, height: box.height)) }
                if !(isLast && ends) { path.addRect(CGRect(x: box.maxX - radius, y: box.minY, width: radius, height: box.height)) }
                context.addPath(path)
                context.fillPath()
            }
        }
    }
}

extension NSAttributedString.Key {
    /// Every second piece of a chain in a cell. TextKit 1 takes a time that grows as the square of the length for one long
    /// chain, and lays out runs of different attributes apart. Nothing is drawn for it.
    static let pieceInCell = NSAttributedString.Key("znotes.piece")
    /// Code in the text of a cell: `CodeInCell`.
    static let codeInCell = NSAttributedString.Key("znotes.code")
    /// Another background in a cell: its token. The color is taken when it is drawn, as it depends on the background of the editor.
    static let backgroundInCell = NSAttributedString.Key("znotes.background")
    /// A mark that is only there to hold the room for the padding of code: nobody reads it.
    static let codeEdge = NSAttributedString.Key("znotes.codeEdge")
}

/// The value of an attribute has to be an object.
final class CodeInCell: NSObject {
    let code: PageLook.Code
    /// Where it is in the source: two of them next to each other are not one.
    private let location: Int

    init(_ code: PageLook.Code, at location: Int) { (self.code, self.location) = (code, location) }

    override func isEqual(_ other: Any?) -> Bool {
        guard let other = other as? CodeInCell else { return false }
        return code == other.code && location == other.location
    }

    override var hash: Int { location }
}

/// Lays out the text of a cell: the one that is drawn and the one that is typed stand at the same place.
final class CellLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    /// Of the text of the table.
    var font = NSFont.systemFont(ofSize: 13) {
        didSet {
            guard font !== oldValue, font != oldValue else { return }
            (lineHeight, baseline) = Self.metrics(font)
            invalidateLayout(forCharacterRange: NSRange(location: 0, length: textStorage?.length ?? 0), actualCharacterRange: nil)
        }
    }
    private(set) lazy var lineHeight = Self.metrics(font).height
    private lazy var baseline = Self.metrics(font).baseline

    /// The letters stand in the middle of the row.
    private static func metrics(_ font: NSFont) -> (height: CGFloat, baseline: CGFloat) {
        let height = PageLook.lineHeight(font)
        return (height, ((height - font.ascender + font.descender) / 2 + font.ascender).rounded())
    }

    override init() {
        super.init()
        delegate = self
    }

    required init?(coder: NSCoder) { fatalError() }

    /// All the rows have one baseline, whatever letters are in them. Only what does not fit makes a row higher.
    func layoutManager(_ layoutManager: NSLayoutManager, shouldSetLineFragmentRect rect: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect used: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                       in container: NSTextContainer, forGlyphRange glyphs: NSRange) -> Bool {
        let below = rect.pointee.height - baselineOffset.pointee, baseline = max(baselineOffset.pointee, baseline)
        rect.pointee.size.height = max(lineHeight, baseline + below)
        used.pointee.size.height = rect.pointee.height
        used.pointee.origin.y = rect.pointee.minY
        baselineOffset.pointee = baseline
        return true
    }

    /// The row of a cell without text.
    override func setExtraLineFragmentRect(_ rect: NSRect, usedRect used: NSRect, textContainer: NSTextContainer) {
        var rect = rect, used = used
        (rect.size.height, used.size.height) = (lineHeight, lineHeight)
        super.setExtraLineFragmentRect(rect, usedRect: used, textContainer: textContainer)
    }

    override func drawBackground(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphs, at: origin)
        guard let storage = textStorage, let context = NSGraphicsContext.current?.cgContext else { return }
        let whole = NSRange(location: 0, length: storage.length), drawn = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        // As high as the letters, not as the row.
        storage.enumerateAttribute(.backgroundInCell, in: whole) { value, range, _ in
            guard let token = value as? UInt32, NSIntersectionRange(range, drawn).length > 0, let color = Theme.color(token: token) else { return }
            context.setFillColor(color.cgColor)
            for part in parts(of: range, at: origin) {
                context.fill(CGRect(x: part.left, y: part.baseline - font.ascender, width: part.right - part.left, height: font.ascender - font.descender))
            }
        }
        // From its first letter: a part of the text may be drawn alone.
        storage.enumerateAttribute(.codeInCell, in: whole) { value, range, _ in
            guard let mark = value as? CodeInCell, NSIntersectionRange(range, drawn).length > 0 else { return }
            var parts = parts(of: range, at: origin)
            guard !parts.isEmpty else { return }
            if mark.code.padsStart { parts[0].left -= mark.code.padding.width }
            if mark.code.padsEnd { parts[parts.count - 1].right += mark.code.padding.width }
            mark.code.fill(parts, in: context)
        }
    }

    /// The places of these characters in the rows, and the baselines of the rows.
    private func parts(of range: NSRange, at origin: NSPoint) -> [(left: CGFloat, right: CGFloat, baseline: CGFloat)] {
        let own = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var parts: [(left: CGFloat, right: CGFloat, baseline: CGFloat)] = []
        enumerateLineFragments(forGlyphRange: own) { row, _, container, line, _ in
            let part = NSIntersectionRange(line, own)
            guard part.length > 0 else { return }
            let place = self.boundingRect(forGlyphRange: part, in: container)
            // The place of a letter in an index is already above or below the baseline.
            let raise = self.textStorage?.attribute(.baselineOffset, at: self.characterIndexForGlyph(at: part.location), effectiveRange: nil) as? CGFloat ?? 0
            let baseline = origin.y + row.minY + self.location(forGlyphAt: part.location).y + raise
            parts.append((origin.x + place.minX, origin.x + place.maxX, baseline))
        }
        return parts
    }
}
