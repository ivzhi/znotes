import Foundation

/// Console tabs of one window as stored in the session journal. Shell processes do not survive a restart;
/// tabs come back as new shells started in the saved folders.
public struct ConsoleState: Codable, Equatable, Sendable {
    public var tabs: [ConsoleTabState]
    public var activeIndex: Int

    public init(tabs: [ConsoleTabState] = [], activeIndex: Int = 0) {
        self.tabs = tabs
        self.activeIndex = activeIndex
    }

    /// `$HOME` of the process (tests and `HOME=… znotes` override it); the account's home otherwise.
    public static var homeDirectory: String {
        ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
    }

    /// A folder that no longer exists is replaced by the home folder.
    public static func resolveCwd(_ path: String, fileExists: (String) -> Bool = { p in
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: p, isDirectory: &d) && d.boolValue
    }, home: String = ConsoleState.homeDirectory) -> String {
        !path.isEmpty && fileExists(path) ? path : home
    }
}

public struct ConsoleTabState: Codable, Equatable, Sendable {
    public var cwd: String
    public init(cwd: String) { self.cwd = cwd }
}
