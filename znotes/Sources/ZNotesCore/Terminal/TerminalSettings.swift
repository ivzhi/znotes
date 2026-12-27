import Foundation

/// The `terminal` section of settings.json. Every key is optional; wrong types fall back to defaults key by key.
public struct TerminalSettings: Codable, Equatable, Sendable {
    /// Path of the shell; nil means the user's login shell from the system account (`pw_shell`).
    public var shell: String?
    /// Empty: login shell (`argv[0] = -name`). Otherwise the shell is started with exactly these arguments.
    public var shellArgs: [String] = []
    /// Extra environment variables, applied over the base environment.
    public var env: [String: String] = [:]
    /// Bundle id of the external terminal used by "Open Folder in External Terminal"; nil means Terminal.app.
    public var externalTerminal: String?
    public var scrollbackLines = 5000
    public static let scrollbackLimits = 0...100_000
    /// ⌥ acts as Meta (⌥B = back one word). Off by default so ⌥-characters can still be typed.
    public var optionAsMeta = false
    /// Programs in the terminal may put text on the clipboard (OSC 52). Off by default.
    public var allowClipboardWrite = false
    /// nil: the editor's monospaced font.
    public var fontName: String?
    public var fontSize: Double?

    /// The settings window and the fields of several lines: one argument, or one `NAME=value`, on each line. Spaces are a part
    /// of it. Empty lines at the end do not count.
    public static func arguments(fromLines text: String) -> [String] {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    public enum EnvironmentLineError: Error, Equatable {
        /// No "=", nothing before it, or a space in the name ("export A=1").
        case noName(line: String)
        case twice(name: String)
    }

    /// Empty lines do not count. The name ends at the first "=" and has no spaces.
    public static func environment(fromLines text: String) throws -> [String: String] {
        var env: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline).map(String.init) {
            guard let equals = line.firstIndex(of: "="), equals > line.startIndex, !line[..<equals].contains(where: \.isWhitespace) else {
                throw EnvironmentLineError.noName(line: line)
            }
            let name = String(line[..<equals])
            guard env.updateValue(String(line[line.index(after: equals)...]), forKey: name) == nil else {
                throw EnvironmentLineError.twice(name: name)
            }
        }
        return env
    }

    public static func lines(of environment: [String: String]) -> String {
        environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
    }

    public static let defaultExternalTerminal = "com.apple.Terminal"

    public init() {}

    /// Decodes a section parsed by `JSONSerialization`; anything missing or of the wrong type keeps its default.
    public init(json: Any?) {
        guard let d = json as? [String: Any] else { return }
        if let s = d["shell"] as? String, !s.isEmpty { shell = s }
        if let a = d["shellArgs"] as? [Any], a.allSatisfy({ $0 is String }) { shellArgs = a.compactMap { $0 as? String } }
        if let e = d["env"] as? [String: Any] {
            for (k, v) in e { if let s = v as? String { env[k] = s } }
        }
        if let s = d["externalTerminal"] as? String, !s.isEmpty { externalTerminal = s }
        if let n = (d["scrollbackLines"] as? NSNumber), !(d["scrollbackLines"] is Bool) {
            scrollbackLines = min(Self.scrollbackLimits.upperBound, max(Self.scrollbackLimits.lowerBound, n.intValue))
        }
        if let b = d["optionAsMeta"] as? Bool { optionAsMeta = b }
        if let b = d["allowClipboardWrite"] as? Bool { allowClipboardWrite = b }
        if let s = d["fontName"] as? String, !s.isEmpty { fontName = s }
        if let n = d["fontSize"] as? NSNumber, !(d["fontSize"] is Bool), n.doubleValue >= 6 { fontSize = min(72, n.doubleValue) }
    }

    public init(from decoder: Decoder) throws {
        self.init(json: try JSONValue(from: decoder).any)
    }

    public func encode(to encoder: Encoder) throws {
        try JSONValue(any: json).encode(to: encoder)
    }

    /// Plain JSON form (null for unset optionals) used when writing the section back.
    public var json: [String: Any] {
        [
            "shell": shell as Any? ?? NSNull(),
            "shellArgs": shellArgs,
            "env": env,
            "externalTerminal": externalTerminal as Any? ?? NSNull(),
            "scrollbackLines": scrollbackLines,
            "optionAsMeta": optionAsMeta,
            "allowClipboardWrite": allowClipboardWrite,
            "fontName": fontName as Any? ?? NSNull(),
            "fontSize": fontSize as Any? ?? NSNull(),
        ]
    }

    /// Reads the `terminal` section from a settings file; a missing or unparsable file gives defaults.
    public static func load(from url: URL = AppPaths.settingsFile) -> TerminalSettings {
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return TerminalSettings() }
        return TerminalSettings(json: root["terminal"])
    }
}
