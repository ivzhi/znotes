import AppKit
import ZNotesCore

/// The stroke of a text marker behind the name of a file with unsaved changes. Its edge is uneven as if drawn by hand;
/// the same file always gets the same stroke.
final class MarkerView: NSView {
    struct Colors {
        let stroke: HexColor
        let text: HexColor
    }

    /// The text has its own color on the stroke, so it can be read on any row, a selected one too.
    static let light = Colors(stroke: HexColor(rgb: 0xFFB3D1), text: HexColor(rgb: 0x3A0A20))
    static let dark = Colors(stroke: HexColor(rgb: 0x8E3B6B), text: HexColor(rgb: 0xFFFFFF))

    static let strokeColor = dynamic(\.stroke)
    static let textColor = dynamic(\.text)

    private static func dynamic(_ part: KeyPath<Colors, HexColor>) -> NSColor {
        func color(_ c: HexColor) -> NSColor {
            NSColor(srgbRed: CGFloat(c.red) / 255, green: CGFloat(c.green) / 255, blue: CGFloat(c.blue) / 255, alpha: 1)
        }
        let (l, d) = (color(light[keyPath: part]), color(dark[keyPath: part]))
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? d : l }
    }

    /// What the shape is made from: the path of the file.
    var seed = "" { didSet { if oldValue != seed { needsDisplay = true } } }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        Self.strokeColor.setFill()
        Self.path(in: bounds, seed: seed).fill()
    }

    /// Two strokes, one over the other: the ends do not match and the edges go up and down a little.
    static func path(in rect: NSRect, seed: String) -> NSBezierPath {
        var random = Random(seed)
        let path = NSBezierPath()
        guard rect.width > 8, rect.height > 4 else { return path }
        path.windingRule = .nonZero
        let h = rect.height, wave = h * 0.09, end = min(5, rect.width * 0.08)
        for (from, to) in [(0.0, 0.62), (0.36, 1.0)] as [(CGFloat, CGFloat)] {
            let left = random.next() * end, right = random.next() * end, slant = (random.next() - 0.5) * wave
            let x0 = rect.minX + left, x1 = rect.maxX - right
            let steps = max(2, Int((x1 - x0) / 16))
            func edge(_ y: CGFloat, _ i: Int) -> NSPoint {
                let t = CGFloat(i) / CGFloat(steps)
                let up = min(max(y + (random.next() - 0.5) * 2 * wave + slant * (t - 0.5) * 2, 0), h)
                return NSPoint(x: x0 + (x1 - x0) * t, y: rect.minY + up)
            }
            let top = (0...steps).map { edge(h * to - wave, $0) }, bottom = (0...steps).reversed().map { edge(h * from + wave, $0) }
            path.move(to: top[0])
            curve(path, through: top)
            // The rounded, slightly torn end of the stroke.
            path.curve(to: bottom[0], controlPoint1: NSPoint(x: min(rect.maxX, x1 + right), y: top[steps].y - h * 0.12),
                       controlPoint2: NSPoint(x: min(rect.maxX, x1 + right * 0.4), y: bottom[0].y + h * 0.12))
            curve(path, through: bottom)
            path.curve(to: top[0], controlPoint1: NSPoint(x: max(rect.minX, x0 - left), y: bottom[steps].y + h * 0.12),
                       controlPoint2: NSPoint(x: max(rect.minX, x0 - left * 0.4), y: top[0].y - h * 0.12))
            path.close()
        }
        return path
    }

    private static func curve(_ path: NSBezierPath, through points: [NSPoint]) {
        for (a, b) in zip(points, points.dropFirst()) {
            let half = (b.x - a.x) / 2
            path.curve(to: b, controlPoint1: NSPoint(x: a.x + half, y: a.y), controlPoint2: NSPoint(x: b.x - half, y: b.y))
        }
    }

    /// `Hasher` gives other numbers in every run of the program.
    private struct Random {
        private var state: UInt64 = 0xCBF2_9CE4_8422_2325

        init(_ seed: String) { for b in seed.utf8 { state = (state ^ UInt64(b)) &* 0x100_0000_01B3 } }

        /// 0…1
        mutating func next() -> CGFloat {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ z >> 30) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ z >> 27) &* 0x94D0_49BB_1331_11EB
            return CGFloat((z ^ z >> 31) >> 11) / CGFloat(1 << 53)
        }
    }
}
