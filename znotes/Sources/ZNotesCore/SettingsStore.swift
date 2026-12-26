import Foundation

/// The settings in effect and the only writer of settings.json. A change reads the file afresh, sets its own keys and keeps
/// the rest. A file that cannot be parsed is never written; without a file the settings stay, and the next change
/// creates it with all of them. For the main thread only.
public final class SettingsStore {
    /// A key by its path, such as ["terminal", "shell"], and its new value; nil removes the key.
    public typealias Edit = (path: [String], value: JSONValue?)

    public private(set) var settings = AppSettings()
    /// The file is there but is not a JSON object or cannot be read: the settings stay as they were and cannot be changed.
    public private(set) var isUnreadable = false

    /// The settings are others now: before, after.
    public var onChange: (AppSettings, AppSettings) -> Void = { _, _ in }
    public var onReadabilityChange: () -> Void = {}
    /// The file has just been written.
    public var onWrite: () -> Void = {}
    /// A write that was put off has failed; the settings are back to the saved ones. `change` throws its own error.
    public var onDelayedWriteError: (Error) -> Void = { _ in }

    private let url: URL
    /// Changes that follow a write sooner than this are written together.
    private let interval: TimeInterval
    /// The settings without the edits that wait.
    private var saved = AppSettings()
    /// Edits in effect that are not in the file yet.
    private var waiting: [Edit] = []
    private var timer: Timer?
    private var lastWrite = -Double.infinity

    public init(url: URL = AppPaths.settingsFile, interval: TimeInterval = 0.5) {
        self.url = url
        self.interval = interval
    }

    deinit { timer?.invalidate() }

    /// At launch: brings a file of an older build up to date, creates a missing one, reads it.
    public func start() {
        AppSettings.migrate(at: url)
        try? createFileIfMissing()
        AppSettings.addColorsSection(at: url)
        reload()
        lastWrite = -Double.infinity
    }

    /// The file may have changed: another program, a tab with it, or our own write (then nothing happens).
    public func reload() {
        guard let file = try? read() else { return }
        apply(Self.decode(Self.set(waiting, in: file.root)))
        if !waiting.isEmpty { writeLater() }
    }

    /// Applies the edits at once. Writes them at once too, or together with the ones that follow when the last write
    /// was a moment ago. Throws `SettingsFile.UpdateError`; then nothing has changed.
    public func change(_ edits: [Edit]) throws {
        let file = try read()
        let all = waiting.filter { old in !edits.contains { $0.path == old.path } } + edits
        let root = Self.set(all, in: file.root)
        if waiting.isEmpty, ProcessInfo.processInfo.systemUptime - lastWrite >= interval {
            do { try write(root, over: file) } catch {
                apply(saved)
                throw error
            }
        } else {
            waiting = all
            writeLater()
        }
        apply(Self.decode(root))
    }

    /// Writes what waits. While the file cannot be parsed the edits go on waiting for its repair.
    public func flush(reportingErrors: Bool = true) {
        timer?.invalidate()
        timer = nil
        guard !waiting.isEmpty, let file = try? read() else { return }
        let root = Self.set(waiting, in: file.root)
        do {
            try write(root, over: file)
            apply(Self.decode(root))
        } catch {
            waiting = []
            apply(saved)
            if reportingErrors { onDelayedWriteError(error) }
        }
    }

    /// A missing or empty file gets the settings in effect.
    public func createFileIfMissing() throws {
        guard let file = try? read(), !file.exists else { return }
        try write(Self.set(waiting, in: file.root), over: file)
    }

    private typealias File = (root: JSONValue, exists: Bool)

    /// Without a file: what a new one starts with.
    private func read() throws -> File {
        do {
            let root = try SettingsFile.read(url)
            if let root { saved = Self.decode(root) }
            setUnreadable(false)
            return (root ?? Self.object(saved), root != nil)
        } catch {
            setUnreadable(true)
            throw error
        }
    }

    private func write(_ root: JSONValue, over file: File) throws {
        if !file.exists || root != file.root {
            try SettingsFile.write(root, to: url)
            lastWrite = ProcessInfo.processInfo.systemUptime
        }
        timer?.invalidate()
        timer = nil
        waiting = []
        saved = Self.decode(root)
        onWrite()
    }

    /// A timer, not the main queue: an alert about the failure must not hold the queue up.
    private func writeLater() {
        guard timer == nil else { return }
        let delay = max(0, lastWrite + interval - ProcessInfo.processInfo.systemUptime)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in self?.flush() }
        RunLoop.main.add(timer, forMode: .common) // also while a stepper is held down
        self.timer = timer
    }

    private func apply(_ new: AppSettings) {
        guard new != settings else { return }
        let old = settings
        settings = new
        onChange(old, new)
    }

    private func setUnreadable(_ value: Bool) {
        guard value != isUnreadable else { return }
        isUnreadable = value
        onReadabilityChange()
    }

    private static func set(_ edits: [Edit], in root: JSONValue) -> JSONValue {
        edits.reduce(root) { SettingsFile.set($0, $1.path[...], $1.value) }
    }

    private static func decode(_ root: JSONValue) -> AppSettings {
        (try? JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(root))) ?? AppSettings()
    }

    /// All settings, with the current version: the next launch must not take the file for one of an older build.
    private static func object(_ settings: AppSettings) -> JSONValue {
        var s = settings
        s.settingsVersion = AppSettings.currentVersion
        return (try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(s))) ?? .object([:])
    }
}
