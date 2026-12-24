import AppKit

/// Starts znotes again once this process has ended: two copies must not work with one session.
enum AppRestart {
    /// Called when quitting is decided. A helper waits for the end of this process and then opens the app.
    static func startAgainAfterExit() {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The pipe has no other writer, so `cat` ends together with this process, however it ends.
        let alive = Pipe()
        _ = fcntl(alive.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        helper.arguments = ["-c", "/bin/cat >/dev/null; exec \"$@\"", "znotes-restart"]
            + command(bundle: Bundle.main.bundleURL, executable: Bundle.main.executableURL,
                      arguments: Array(CommandLine.arguments.dropFirst()), environment: nextEnvironment)
        helper.environment = nextEnvironment
        helper.standardInput = alive
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        do {
            try helper.run()
            pipe = alive
        } catch {
            NSLog("znotes: cannot restart: %@", error.localizedDescription)
        }
    }

    /// Open until the process ends.
    nonisolated(unsafe) private static var pipe: Pipe?

    /// A test script is not run twice.
    private static var nextEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["ZNOTES_TEST_SCRIPT"] = env.removeValue(forKey: "ZNOTES_TEST_RESTART_SCRIPT")
        return env
    }

    /// Files from the command line are not repeated (they are tabs of the session by now), `-Key Value` overrides are.
    static func command(bundle: URL, executable: URL?, arguments: [String], environment: [String: String]) -> [String] {
        let overrides = AppController.defaultsOverrides(in: arguments)
        guard bundle.pathExtension == "app" else { return [executable?.path ?? CommandLine.arguments[0]] + overrides }
        // `open` does not pass the environment on. -n: macOS may still list the process that has just ended.
        var command = ["/usr/bin/open", "-n"]
        for (key, value) in environment.sorted(by: { $0.key < $1.key }) where key.hasPrefix("ZNOTES_") {
            command += ["--env", "\(key)=\(value)"]
        }
        command.append(bundle.path)
        if !overrides.isEmpty { command += ["--args"] + overrides }
        return command
    }
}
