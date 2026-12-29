import Foundation

/// What a ⌘-click on a link in the terminal does. Nil for a link that is not opened at all.
public enum TerminalLink: Equatable {
    /// Opened at once: a web page or a mail address.
    case open(URL)
    /// Shown in Finder: absolute paths, the first one that exists. `/a.swift:12:4` may be the file `/a.swift`.
    case file([String])
    /// Opened in another application after a question.
    case ask(URL)

    /// Longer addresses do not fit into the question.
    static let longestAsked = 1000

    public init?(_ link: String) {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased() else {
            self.init(path: (link as NSString).expandingTildeInPath)
            return
        }
        switch scheme {
        case "http", "https":
            guard url.host?.isEmpty == false else { return nil }
            self = .open(url)
        case "mailto":
            self = .open(url)
        case "file":
            guard ["", "localhost"].contains(url.host?.lowercased() ?? "") else { return nil }
            self.init(path: url.path)
        default:
            guard url.absoluteString.count <= Self.longestAsked else { return nil }
            self = .ask(url)
        }
    }

    /// The current folder of the program that printed the link is not known: only absolute paths.
    private init?(path: String) {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        let place = path.range(of: #":[0-9]+(:[0-9]+)?\z"#, options: .regularExpression)
        self = .file([path] + (place.map { [String(path[..<$0.lowerBound])] } ?? []))
    }
}
