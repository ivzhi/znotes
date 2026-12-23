import Foundation

/// Terminal apps that "Open Folder in External Terminal" can target.
public struct ExternalTerminal: Equatable, Sendable {
    public enum Launch: Equatable, Sendable {
        /// `NSWorkspace.open([folder], withApplicationAt:)`.
        case openFolder
        /// Run an executable inside the app bundle; `{dir}` in arguments is replaced by the folder.
        case cli(relativePath: String, args: [String])
    }
    public var bundleID: String
    public var name: String
    public var launch: Launch
}

/// Everything platform-specific the launcher needs; replaced by a fake in tests.
public protocol ExternalTerminalHost {
    func applicationURL(bundleID: String) -> URL?
    func openFolder(_ folder: URL, withApplicationAt app: URL) throws
    func run(executable: URL, arguments: [String]) throws
}

public enum ExternalTerminalError: Error, Equatable {
    case notInstalled(name: String)
    case unknown(bundleID: String)
    case failed(name: String, message: String)
}

public enum ExternalTerminals {
    public static let all: [ExternalTerminal] = [
        ExternalTerminal(bundleID: "com.apple.Terminal", name: "Terminal", launch: .openFolder),
        ExternalTerminal(bundleID: "com.googlecode.iterm2", name: "iTerm2", launch: .openFolder),
        ExternalTerminal(bundleID: "com.mitchellh.ghostty", name: "Ghostty", launch: .openFolder),
        ExternalTerminal(bundleID: "dev.warp.Warp-Stable", name: "Warp", launch: .openFolder),
        ExternalTerminal(bundleID: "com.github.wez.wezterm", name: "WezTerm",
                         launch: .cli(relativePath: "Contents/MacOS/wezterm-gui", args: ["start", "--cwd", "{dir}"])),
        ExternalTerminal(bundleID: "net.kovidgoyal.kitty", name: "kitty",
                         launch: .cli(relativePath: "Contents/MacOS/kitty", args: ["--directory", "{dir}"])),
        ExternalTerminal(bundleID: "org.alacritty", name: "Alacritty",
                         launch: .cli(relativePath: "Contents/MacOS/alacritty", args: ["--working-directory", "{dir}"])),
    ]

    public static func terminal(bundleID: String) -> ExternalTerminal? { all.first { $0.bundleID == bundleID } }

    public static func installed(host: ExternalTerminalHost) -> [ExternalTerminal] {
        all.filter { host.applicationURL(bundleID: $0.bundleID) != nil }
    }

    /// Opens `folder` in the terminal with this bundle id (nil → Terminal.app).
    public static func open(folder: URL, bundleID: String?, host: ExternalTerminalHost) throws {
        let id = bundleID ?? TerminalSettings.defaultExternalTerminal
        guard let t = terminal(bundleID: id) else { throw ExternalTerminalError.unknown(bundleID: id) }
        guard let app = host.applicationURL(bundleID: id) else { throw ExternalTerminalError.notInstalled(name: t.name) }
        do {
            switch t.launch {
            case .openFolder:
                try host.openFolder(folder, withApplicationAt: app)
            case let .cli(relative, args):
                try host.run(executable: app.appendingPathComponent(relative),
                             arguments: args.map { $0.replacingOccurrences(of: "{dir}", with: folder.path) })
            }
        } catch {
            throw ExternalTerminalError.failed(name: t.name, message: error.localizedDescription)
        }
    }
}
