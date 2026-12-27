import Darwin
import Foundation
import ZNotesCore

/// One plugin known to znotes: installed by the user or built into the app bundle.
public struct PluginRecord: Codable, Equatable, Sendable {
    public var id: String
    /// Directory relative to `plugins/` (installed) or absolute (built-in).
    public var directory: String
    public var enabled: Bool
    /// Why the plugin was disabled by znotes (error, panic, crash); nil when the user turned it off. In the language of
    /// that moment: older versions of znotes know only this text and write it without `disabledMessage`.
    public var disabledReason: String?
    /// The same reason for any language.
    public var disabledMessage: LMessage?
    /// Folder it was installed from ("Reinstall from Folder").
    public var source: String?
    public var builtin: Bool?
    /// Code of the language for a language plugin. Kept here too: znotes knows what the plugin is even when its files are damaged.
    public var language: String?

    public init(id: String, directory: String, enabled: Bool, source: String? = nil, builtin: Bool? = nil, language: String? = nil) {
        self.id = id
        self.directory = directory
        self.enabled = enabled
        self.source = source
        self.builtin = builtin
        self.language = language
    }

    public var languageTag: LanguageTag? { language.flatMap { LanguageTag($0) } }

    /// Why znotes disabled the plugin, to show in this language. A reason saved by an older version stays as it was written.
    public func disabledReason(in language: LanguageTag) -> String? { disabledMessage?.text(in: language) ?? disabledReason }
}

/// A folder inspected before installation.
public struct PluginCandidate: Sendable {
    public var folder: URL
    public var manifest: PluginManifest
    /// The folder (or a file in it) carries `com.apple.quarantine`: it came from the internet.
    public var quarantined: Bool
    /// An installed plugin with the same id (reinstall / update).
    public var replaces: String?
}

/// Installed plugins in `<support>/plugins/` and their state in `plugins/state.json`.
///
/// Every installation goes to a new directory `<id>/<version>-<seq>/`, so `dlopen` of a reinstalled build never
/// returns the image of the previous one. Directories no longer referenced are removed at the next launch
/// (a loaded image stays mapped until the process exits).
public final class PluginStore {
    public let root: URL
    /// Read-only plugins shipped in `znotes.app/Contents/Resources/Plugins`.
    public let builtinRoot: URL?
    private struct State: Codable {
        var nextSeq = 1
        var plugins: [String: PluginRecord] = [:]
    }
    private var state = State()
    /// Read once, at launch: they come with the app and do not change while it runs. `records` is asked for on the main
    /// thread at any time, also when the session is saved, and must not wait for the disk.
    private let builtins: [PluginRecord]
    private let fm = FileManager.default
    public static let quarantineAttribute = "com.apple.quarantine"

    public init(root: URL = AppPaths.supportDirectory.appendingPathComponent("plugins", isDirectory: true),
                builtinRoot: URL? = PluginStore.defaultBuiltinRoot) {
        self.root = root
        self.builtinRoot = builtinRoot
        builtins = Self.readBuiltins(in: builtinRoot)
        load()
    }

    public static var defaultBuiltinRoot: URL? {
        if let o = ProcessInfo.processInfo.environment["ZNOTES_BUILTIN_PLUGINS_DIR"], !o.isEmpty { return URL(fileURLWithPath: o) }
        // Not Contents/PlugIns: codesign takes a folder there for a nested bundle and refuses to sign the app.
        let u = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Plugins", isDirectory: true)
        return Bundle.main.bundleURL.pathExtension == "app" ? u : nil
    }

    var stateURL: URL { root.appendingPathComponent("state.json") }

    private func load() {
        guard let data = try? Data(contentsOf: stateURL), let s = try? JSONDecoder().decode(State.self, from: data) else { return }
        state = s
    }

    private func save() {
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(state) { try? AtomicFile.write(data, to: stateURL, fullSync: false, preservePermissions: false) }
    }

    // MARK: Listing

    /// Installed and built-in plugins, sorted by id (the load order).
    public var records: [PluginRecord] {
        // A built-in plugin this build does not have: its record stays in the state, but there is nothing to load.
        var all = state.plugins.filter { $0.value.builtin != true }
        for b in builtins where all[b.id] == nil {
            var r = b
            if let saved = state.plugins[b.id] {
                r.enabled = saved.enabled
                r.disabledReason = saved.disabledReason
                r.disabledMessage = saved.disabledMessage
            }
            all[b.id] = r
        }
        return all.values.sorted { $0.id < $1.id }
    }

    public func record(_ id: String) -> PluginRecord? { records.first { $0.id == id } }

    public func directory(of r: PluginRecord) -> URL {
        r.builtin == true ? URL(fileURLWithPath: r.directory, isDirectory: true) : root.appendingPathComponent(r.directory, isDirectory: true)
    }

    private static func readBuiltins(in root: URL?) -> [PluginRecord] {
        guard let root, let dirs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return dirs.compactMap { d in
            guard let m = try? ManifestValidator.read(folder: d) else { return nil }
            return PluginRecord(id: m.id, directory: d.path, enabled: true, builtin: true, language: m.language?.code)
        }
    }

    var builtinIDs: Set<String> { Set(builtins.map(\.id)) }

    // MARK: State

    public func setEnabled(_ id: String, _ enabled: Bool, reason: LMessage? = nil) {
        var r = state.plugins[id] ?? record(id)
        guard r != nil else { return }
        r!.enabled = enabled
        r!.disabledMessage = enabled ? nil : reason
        r!.disabledReason = r!.disabledMessage?.text()
        state.plugins[id] = r
        save()
    }

    // MARK: Install

    /// Validates a folder before asking the user: manifest, library present, no symbolic links, no clash with a
    /// built-in plugin.
    public func inspect(_ folder: URL) throws -> PluginCandidate {
        let folder = folder.standardizedFileURL
        let m = try ManifestValidator.read(folder: folder)
        if m.language != nil { return try inspectLanguage(folder, m) }
        if let link = Self.firstSymlink(in: folder) { throw PluginError.symlinkInPlugin(link) }
        var isDir: ObjCBool = false
        let lib = folder.appendingPathComponent(m.library)
        guard fm.fileExists(atPath: lib.path, isDirectory: &isDir), !isDir.boolValue else { throw PluginError.libraryMissing(m.library) }
        if builtinIDs.contains(m.id) { throw PluginError.builtinConflict(m.id) }
        return PluginCandidate(folder: folder, manifest: m, quarantined: Self.isQuarantined(folder),
                               replaces: installedID(m.id))
    }

    func installedID(_ id: String) -> String? { state.plugins[id] != nil ? id : nil }

    /// Copies the folder into a fresh directory, removes the quarantine attribute from the copy when
    /// `stripQuarantine` (the source is never touched) and enables the plugin. Nothing is created outside
    /// `plugins/` and nothing is left behind on failure.
    @discardableResult
    public func install(_ candidate: PluginCandidate, stripQuarantine: Bool) throws -> PluginRecord {
        let m = candidate.manifest
        if m.language != nil { return try installLanguage(candidate) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        do { try fm.copyItem(at: candidate.folder, to: staging) } catch { throw PluginError.copyFailed(error.localizedDescription) }
        // The folder may have changed between inspect and copy: check the copy again.
        if let link = Self.firstSymlink(in: staging) { throw PluginError.symlinkInPlugin(link) }
        let lib = staging.appendingPathComponent(m.library).resolvingSymlinksInPath().path
        guard lib.hasPrefix(staging.resolvingSymlinksInPath().path + "/") else { throw PluginError.libraryOutsideInstall }
        if stripQuarantine { Self.removeQuarantine(in: staging) }
        return try adopt(staging, candidate)
    }

    /// Moves a checked copy to its place and records the plugin.
    func adopt(_ staging: URL, _ candidate: PluginCandidate) throws -> PluginRecord {
        let m = candidate.manifest
        let seq = state.nextSeq
        let rel = "\(m.id)/\(m.version)-\(seq)"
        let dest = root.appendingPathComponent(rel, isDirectory: true)
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try fm.moveItem(at: staging, to: dest) } catch { throw PluginError.copyFailed(error.localizedDescription) }
        state.nextSeq = seq + 1
        let r = PluginRecord(id: m.id, directory: rel, enabled: true, source: candidate.folder.path, language: m.language?.code)
        state.plugins[m.id] = r
        save()
        return r
    }

    /// Forgets the plugin and removes all its installed directories.
    public func uninstall(_ id: String) {
        guard record(id)?.builtin != true else { return }
        state.plugins[id] = nil
        save()
        try? fm.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
        try? fm.removeItem(at: dataDirectory(id))
    }

    // MARK: Plugin data

    /// Files a plugin keeps for itself (`host.data_dir`). Outside `plugins/`: that folder is cleaned at every launch.
    public func dataDirectory(_ id: String) -> URL {
        root.deletingLastPathComponent().appendingPathComponent("plugin-data", isDirectory: true).appendingPathComponent(id, isDirectory: true)
    }

    func makeDataDirectory(_ id: String) -> URL? {
        let dir = dataDirectory(id)
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return nil }
        return dir
    }

    /// At launch: removes directories of older installations, unfinished copies and plugins no longer in the state.
    public func removeUnusedDirectories() {
        guard let ids = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for dir in ids {
            let name = dir.lastPathComponent
            if name.hasPrefix(".staging-") { try? fm.removeItem(at: dir); continue }
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            guard let r = state.plugins[name], r.builtin != true else { try? fm.removeItem(at: dir); continue }
            for v in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where "\(name)/\(v.lastPathComponent)" != r.directory {
                try? fm.removeItem(at: v)
            }
        }
    }

    // MARK: File checks

    /// Relative path of the first symbolic link inside a folder (the folder itself included), if any.
    static func firstSymlink(in folder: URL) -> String? {
        var st = stat()
        if lstat(folder.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK { return "." }
        guard let e = FileManager.default.enumerator(atPath: folder.path) else { return nil }
        while let rel = e.nextObject() as? String {
            if lstat(folder.appendingPathComponent(rel).path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK { return rel }
        }
        return nil
    }

    public static func hasQuarantine(_ path: String) -> Bool {
        getxattr(path, quarantineAttribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    /// The folder or any file in it is quarantined.
    public static func isQuarantined(_ folder: URL) -> Bool {
        if hasQuarantine(folder.path) { return true }
        guard let e2 = FileManager.default.enumerator(atPath: folder.path) else { return false }
        while let rel = e2.nextObject() as? String {
            if hasQuarantine(folder.appendingPathComponent(rel).path) { return true }
        }
        return false
    }

    static func removeQuarantine(in folder: URL) {
        removexattr(folder.path, quarantineAttribute, XATTR_NOFOLLOW)
        guard let e = FileManager.default.enumerator(atPath: folder.path) else { return }
        while let rel = e.nextObject() as? String {
            removexattr(folder.appendingPathComponent(rel).path, quarantineAttribute, XATTR_NOFOLLOW)
        }
    }
}
