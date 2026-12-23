import Foundation

/// How non-printing characters are shown when "Show Invisibles" is on.
public enum Invisibles {
    public enum Kind: Sendable, Equatable {
        case space, tab, lineBreak, unicodeSeparator, noBreakSpace, otherSpace, zeroWidth, control
    }

    public static func kind(of c: unichar) -> Kind? {
        switch c {
        case 0x20: return .space
        case 0x09: return .tab
        case 0x0A, 0x0D: return .lineBreak
        case 0x2028, 0x2029: return .unicodeSeparator
        case 0xA0, 0x202F: return .noBreakSpace
        case 0x1680, 0x2000...0x200A, 0x205F, 0x3000: return .otherSpace
        case 0x00AD, 0x180E, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0xFEFF: return .zeroWidth
        case 0x00...0x1F, 0x7F, 0x80...0x9F: return .control
        default: return nil
        }
    }

    /// Symbol drawn in place of the character.
    public static func symbol(for kind: Kind, lineEnding: LineEnding) -> String {
        switch kind {
        case .space: return "·"
        case .tab: return "→"
        case .lineBreak: return lineEnding.displayName
        case .unicodeSeparator: return "¬"
        case .noBreakSpace: return "°"
        case .otherSpace: return "␣"
        case .zeroWidth: return "‸"
        case .control: return "¤"
        }
    }

    /// Kinds drawn in a warning color: they are easy to confuse with ordinary spaces or are invisible otherwise.
    public static func isSuspicious(_ kind: Kind) -> Bool {
        switch kind {
        case .noBreakSpace, .otherSpace, .zeroWidth, .control: return true
        default: return false
        }
    }
}

/// Finds the bracket matching the one next to the caret.
public enum BracketMatcher {
    static let open: [unichar: unichar] = [0x28: 0x29, 0x5B: 0x5D, 0x7B: 0x7D]
    static let close: [unichar: unichar] = [0x29: 0x28, 0x5D: 0x5B, 0x7D: 0x7B]

    /// Locations of a bracket adjacent to `caret` (the one before it first) and its partner, or nil.
    /// Scans at most `limit` characters.
    public static func match(in s: NSString, caret: Int, limit: Int = 200_000) -> (Int, Int)? {
        for pos in [caret - 1, caret] where pos >= 0 && pos < s.length {
            let c = s.character(at: pos)
            if let partner = open[c], let m = scan(s, from: pos + 1, step: 1, own: c, partner: partner, limit: limit) {
                return (pos, m)
            }
            if let partner = close[c], let m = scan(s, from: pos - 1, step: -1, own: c, partner: partner, limit: limit) {
                return (pos, m)
            }
            if open[c] != nil || close[c] != nil { return nil }
        }
        return nil
    }

    private static func scan(_ s: NSString, from: Int, step: Int, own: unichar, partner: unichar, limit: Int) -> Int? {
        var depth = 0
        var i = from
        var n = 0
        while i >= 0, i < s.length, n < limit {
            let c = s.character(at: i)
            if c == own { depth += 1 } else if c == partner {
                if depth == 0 { return i }
                depth -= 1
            }
            i += step
            n += 1
        }
        return nil
    }
}
