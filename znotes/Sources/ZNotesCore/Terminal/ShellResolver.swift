import Foundation

/// What to execute for a console tab.
public struct ShellLaunch: Equatable, Sendable {
    public var executable: String
    public var args: [String]
    /// `argv[0]`: `-zsh` for a login shell.
    public var execName: String
    public var isLogin: Bool
}

public enum ShellError: Error, Equatable {
    case notExecutable(String)
}

/// Picks the shell like Terminal.app: the account's login shell, started as a login shell.
public enum ShellResolver {
    public static let fallbackShell = "/bin/zsh"

    /// `pw_shell` of the current user.
    public static func accountShell() -> String? {
        guard let pw = getpwuid(getuid()), let sh = pw.pointee.pw_shell else { return nil }
        let s = String(cString: sh)
        return s.isEmpty ? nil : s
    }

    /// The user's own shell (`pw_shell`), or `/bin/zsh` when the account has none.
    public static func userShell(accountShell: String? = ShellResolver.accountShell()) -> String {
        accountShell ?? fallbackShell
    }

    /// Lines of /etc/shells that are absolute paths to executables; comments and blanks are skipped.
    public static func parseEtcShells(_ text: String, isExecutable: (String) -> Bool = defaultIsExecutable) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), line.hasPrefix("/"), isExecutable(line), seen.insert(line).inserted else { continue }
            result.append(line)
        }
        return result
    }

    public static func installedShells(etcShells: URL = URL(fileURLWithPath: "/etc/shells"),
                                       isExecutable: (String) -> Bool = defaultIsExecutable) -> [String] {
        let text = (try? String(contentsOf: etcShells, encoding: .utf8)) ?? ""
        return parseEtcShells(text, isExecutable: isExecutable)
    }

    public static let defaultIsExecutable: (String) -> Bool = { path in
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    public static func resolve(settings: TerminalSettings, userShell: String = ShellResolver.userShell(),
                               isExecutable: (String) -> Bool = defaultIsExecutable) throws -> ShellLaunch {
        let path = settings.shell ?? userShell
        guard isExecutable(path) else { throw ShellError.notExecutable(path) }
        let name = (path as NSString).lastPathComponent
        if settings.shellArgs.isEmpty {
            return ShellLaunch(executable: path, args: [], execName: "-" + name, isLogin: true)
        }
        return ShellLaunch(executable: path, args: settings.shellArgs, execName: name, isLogin: false)
    }
}
