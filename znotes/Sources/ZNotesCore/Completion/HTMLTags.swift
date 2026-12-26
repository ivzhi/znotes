import Foundation

/// What HTML needs to know about its tags: which one to close and where code may go. Asks the scanner of the colors, so
/// a `>` in a string, a comment or a script is not the end of a tag.
public enum HTMLTags {
    /// Elements without content and without a closing tag.
    public static let void: Set<String> = ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta",
                                           "source", "track", "wbr"]
    /// A tag that starts farther back is not looked for.
    static let reach = 20_000
    /// How far to both sides opening and closing tags are paired.
    static let pairReach = 200_000

    /// The closing tag for the `>` at `end`; nil when it does not end an opening tag of an element with content, or
    /// the closing tag it needs is already there.
    public static func closingTag(in text: NSString, greaterThanAt end: Int, scanner: SyntaxHighlighter) -> String? {
        guard end > 0, end < text.length, text.character(at: end) == 0x3E, text.character(at: end - 1) != 0x2F else { return nil }
        let tags = tags(in: text, before: end + 1, scanner: scanner)
        guard let last = tags.last, last.location == end,
              let open = tags.last(where: { text.character(at: $0.location) == 0x3C }) else { return nil }
        let name = text.substring(with: NSRange(location: open.location + 1, length: open.length - 1))
        guard let first = name.first, first.isASCII, first.isLetter, !void.contains(name.lowercased()),
              !isClosed(name, in: text, at: end, scanner: scanner) else { return nil }
        return "</\(name)>"
    }

    /// True when the closing tags of `name` after `end` are enough for every element of that name still open at `end`,
    /// so `<div>` typed inside `<div></div>` is closed and `<div>` in front of its own `</div>` is not.
    private static func isClosed(_ name: String, in text: NSString, at end: Int, scanner: SyntaxHighlighter) -> Bool {
        let after = NSRange(location: end + 1, length: min(pairReach, text.length - end - 1))
        // Most often nothing follows that could close it: the tags are not read then.
        guard text.range(of: "</" + name, options: [.caseInsensitive, .literal], range: after).location != NSNotFound,
              // With the start of the file out of reach, elements open on the left are unknown.
              end < pairReach else { return false }
        let name = name.lowercased()
        var open = 0, spare = 0, nested = 0
        var isOpening = false
        for range in tags(in: text, before: NSMaxRange(after), reach: NSMaxRange(after), scanner: scanner) {
            let tag = text.substring(with: range).lowercased()
            if tag == "<" + name {
                isOpening = true
            } else if tag == "</" + name {
                if range.location < end {
                    open = max(0, open - 1)
                } else if nested > 0 {
                    nested -= 1
                } else {
                    spare += 1
                }
            } else if tag == ">" {
                if isOpening, text.character(at: range.location - 1) != 0x2F {
                    if range.location <= end { open += 1 } else { nested += 1 }
                }
                isOpening = false
            } else if tag.hasPrefix("<") {
                isOpening = false
            }
        }
        return spare >= open
    }

    /// True between tags: not inside one, a script or a style.
    public static func isMarkup(in text: NSString, at location: Int, scanner: SyntaxHighlighter) -> Bool {
        if location > 0 {
            let c = text.character(at: location - 1)
            if c == 0x3C || c == 0x2F && location > 1 && text.character(at: location - 2) == 0x3C { return false }
        }
        let tags = tags(in: text, before: location, scanner: scanner)
        // No tags in all that was read: markup only if that was everything, else the middle of a long script or text.
        guard let last = tags.last else { return location <= reach }
        guard text.substring(with: last) == ">" else { return false }
        guard let open = tags.last(where: { text.character(at: $0.location) == 0x3C }) else { return true }
        let name = text.substring(with: open).dropFirst().lowercased()
        return name != "script" && name != "style"
    }

    private static func tags(in text: NSString, before end: Int, reach: Int = reach,
                             scanner: SyntaxHighlighter) -> [NSRange] {
        let start = max(0, end - reach)
        return scanner.tokens(in: text, range: NSRange(location: start, length: end - start))
            .filter { $0.kind == .tag }.map(\.range)
    }
}
