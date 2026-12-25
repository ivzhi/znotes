import Foundation

/// File paths as words of a shell command line, for zsh, bash and fish.
public enum ShellPath {
    /// The path with a backslash before every ASCII character a shell may treat specially; other characters of Unicode
    /// stay as they are. Nil for a path with a control character (C0, DEL, C1): a terminal would act on it, and no
    /// backslash prevents that.
    public static func escape(_ path: String) -> String? {
        var result = String.UnicodeScalarView()
        for c in path.unicodeScalars {
            switch c.value {
            case 0x00...0x1F, 0x7F...0x9F: return nil
            case 0x80...: break
            default:
                if !plain.contains(c) { result.append("\\") }
            }
            result.append(c)
        }
        return String(result)
    }

    /// The escaped paths separated by spaces; nil when any of them is refused.
    public static func escape(_ paths: [String]) -> String? {
        let words = paths.compactMap(escape)
        return words.count == paths.count ? words.joined(separator: " ") : nil
    }

    private static let plain = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_/.,:=@%+-".unicodeScalars)
}
