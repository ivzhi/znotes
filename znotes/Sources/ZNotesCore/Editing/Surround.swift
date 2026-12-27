import Foundation

/// A bracket, a quote or a mark of markup typed over a selection goes around it, as in an IDE.
public enum Surround {
    /// What the file is: it decides which characters surround.
    public enum Kind: Sendable, Equatable {
        case markdown
        /// HTML and XML.
        case markup
        /// A text with no known language, also a tab without a name.
        case plainText
        /// Any other language.
        case code
    }

    /// `language` is the one in effect for the tab; Markdown and XML have none and are told by the extension.
    public static func kind(language: SyntaxLanguage?, fileExtension: String) -> Kind {
        if let language { return language.id == "html" ? .markup : .code }
        switch fileExtension.lowercased() {
        case "md", "markdown": return .markdown
        case "xml", "xsd", "xsl", "xslt", "svg", "plist": return .markup
        default: return .plainText
        }
    }

    private static let everywhere = ["(": ")", "[": "]", "{": "}", "\"": "\"", "'": "'", "`": "`", "«": "»", "“": "”"]
    private static let quotes = Set("\"'`«»“”„‘’‚‹›".utf16)

    private static func closing(of typed: String, in kind: Kind) -> String? {
        if let closing = everywhere[typed] { return closing }
        switch typed {
        case "*", "_", "~": return kind == .markdown || kind == .plainText ? typed : nil
        case "=": return kind == .markdown ? typed : nil
        case "<": return kind == .markdown || kind == .markup ? ">" : nil
        default: return nil
        }
    }

    /// What to put after `selection` when `typed` goes before it; nil: `typed` replaces the selection, as any text does.
    /// It does so when nothing but spaces, tabs and line breaks is selected, and when one quote is typed over another.
    public static func closing(for typed: String, over selection: NSRange, in text: NSString, kind: Kind) -> String? {
        guard selection.length > 0, let closing = closing(of: typed, in: kind) else { return nil }
        if selection.length == 1, quotes.contains(text.character(at: selection.location)),
           typed.utf16.first.map(quotes.contains) == true { return nil }
        for i in selection.location..<NSMaxRange(selection) {
            switch text.character(at: i) {
            case 0x20, 0x09, 0x0A, 0x0D, 0x85, 0x2028, 0x2029: continue
            default: return closing
            }
        }
        return nil
    }
}
