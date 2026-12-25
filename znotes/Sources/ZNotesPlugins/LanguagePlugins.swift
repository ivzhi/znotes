import Darwin
import Foundation
import ZNotesCore

/// Language plugins: a folder with `plugin.json` and `strings.json` and nothing else. Nothing of a plugin is run.
///
/// Until the language of the process is set (`InterfaceLanguage.applyAtLaunch`) nothing here may ask macOS for a text
/// in the user's language, such as `localizedDescription`.
extension PluginStore {
    static let manifestFile = "plugin.json", stringsFile = "strings.json"
    /// Far above a full translation, which takes about 100 KB.
    static let languageFileLimit = [manifestFile: 64 << 10, stringsFile: 4 << 20]

    // MARK: Which plugin gives a language

    public enum LanguageStatus: Equatable, Sendable {
        case off
        /// Its texts are used when the interface is in its language.
        case active
        /// Another plugin (id) with the same language is used.
        case overridden(by: String)
        /// The language is in znotes itself.
        case base
        case broken(PluginError)
    }

    /// The enabled plugin of every language: a built-in one before an installed one, then by id.
    public func languageProviders(except broken: Set<String> = []) -> [LanguageTag: PluginRecord] {
        let enabled = records.filter { $0.enabled && !broken.contains($0.id) }
        var out: [LanguageTag: PluginRecord] = [:]
        for r in enabled.filter({ $0.builtin == true }) + enabled.filter({ $0.builtin != true }) {
            if let tag = r.languageTag, !InterfaceLanguage.isBase(tag), out[tag] == nil { out[tag] = r }
        }
        return out
    }

    /// What the interface can be in with these plugins.
    public static func availableLanguages(_ providers: [LanguageTag: PluginRecord]) -> AvailableLanguages {
        let builtin = providers.filter { $0.value.builtin == true }.map(\.key)
        return AvailableLanguages(own: InterfaceLanguage.base + builtin, installed: providers.keys.filter { !builtin.contains($0) })
    }

    /// Language plugins as they are on the disk now. Reads all their files.
    public func languageStatuses() -> [String: LanguageStatus] {
        var out: [String: LanguageStatus] = [:]
        var broken: Set<String> = []
        let plugins = records.filter { $0.language != nil }
        for r in plugins {
            do {
                _ = try catalog(of: r)
                out[r.id] = r.enabled ? .active : .off
            } catch {
                broken.insert(r.id)
                out[r.id] = r.enabled ? .broken(error) : .off
            }
        }
        let providers = languageProviders(except: broken)
        for r in plugins where out[r.id] == .active {
            if let tag = r.languageTag, InterfaceLanguage.isBase(tag) { out[r.id] = .base } else
            if let other = r.languageTag.flatMap({ providers[$0] }), other.id != r.id { out[r.id] = .overridden(by: other.id) }
        }
        return out
    }

    /// The language of this run.
    public struct LanguageChoice {
        public var language: LanguageTag
        /// The plugin with its texts; nil for the languages in the code.
        public var plugin: PluginRecord?
        public var catalog: L10nCatalog?
        /// Plugins that were wanted and could not be read.
        public var broken: [String: PluginError] = [:]
    }

    /// Reads only the catalog that is needed. A damaged plugin counts as absent.
    /// - resolve: the language to use when these are available.
    public func chooseLanguage(_ resolve: (AvailableLanguages) -> LanguageTag) -> LanguageChoice {
        var broken: [String: PluginError] = [:]
        while true {
            let providers = languageProviders(except: Set(broken.keys))
            let language = resolve(Self.availableLanguages(providers))
            guard let plugin = providers[language] else { return LanguageChoice(language: language, broken: broken) }
            do {
                return LanguageChoice(language: language, plugin: plugin, catalog: try catalog(of: plugin), broken: broken)
            } catch {
                broken[plugin.id] = error
            }
        }
    }

    // MARK: Files

    /// The texts of an installed or built-in language plugin; checks both files.
    public func catalog(of r: PluginRecord) throws(PluginError) -> L10nCatalog {
        var (manifest, catalog) = try Self.readLanguage(directory(of: r))
        guard manifest.language == r.languageTag else { throw .invalidLanguage(manifest.language?.code ?? "") }
        // The plugins that come with znotes are updated with it and get no help from former keys.
        guard r.builtin == true else { return catalog.withFormerKeys() }
        catalog.isOwn = true
        return catalog
    }

    // MARK: Translation template

    /// The template of a translation: every text of znotes and of the built-in plugins (`make l10n`).
    /// Shipped in `znotes.app/Contents/Resources/lang-template`; nil: not the app.
    public static var templateDirectory: URL? {
        if let o = ProcessInfo.processInfo.environment["ZNOTES_LANG_TEMPLATE_DIR"], !o.isEmpty { return URL(fileURLWithPath: o) }
        let u = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/lang-template", isDirectory: true)
        return Bundle.main.bundleURL.pathExtension == "app" ? u : nil
    }

    public static func readTemplate() -> L10nCatalog? {
        templateDirectory.flatMap { try? readLanguage($0).1 }
    }

    /// Writes the two files of the template into `folder`, which is created when it is not there.
    public static func saveTemplate(to folder: URL) throws(PluginError) {
        guard let source = templateDirectory else { throw .manifestMissing }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for name in [manifestFile, stringsFile] {
                try data(name, in: source).write(to: folder.appendingPathComponent(name), options: .atomic)
            }
        } catch let e as PluginError { throw e } catch { throw .copyFailed(error.localizedDescription) }
    }

    static func readLanguage(_ folder: URL) throws(PluginError) -> (PluginManifest, L10nCatalog) {
        _ = try data(manifestFile, in: folder)
        let manifest: PluginManifest
        do { manifest = try ManifestValidator.read(folder: folder) } catch let e as PluginError { throw e } catch { throw .manifestMissing }
        guard let language = manifest.language else { throw .manifestKeyMissing("language") }
        do {
            return (manifest, try L10nCatalog(language: language, strings: try data(stringsFile, in: folder)))
        } catch let e as PluginError {
            throw e
        } catch L10nCatalog.FileError.unknownFormat(let format) {
            throw .unknownStringsFormat(format)
        } catch L10nCatalog.FileError.invalid(let why) {
            throw .stringsInvalid(why)
        } catch {
            throw .stringsInvalid("\(error)")
        }
    }

    /// A regular file of a sane size.
    private static func data(_ name: String, in folder: URL) throws(PluginError) -> Data {
        let url = folder.appendingPathComponent(name)
        let missing: PluginError = name == manifestFile ? .manifestMissing : .stringsMissing
        var st = stat()
        guard lstat(url.path, &st) == 0 else { throw missing }
        if st.st_mode & S_IFMT == S_IFLNK { throw .symlinkInPlugin(name) }
        guard st.st_mode & S_IFMT == S_IFREG else { throw missing }
        guard st.st_size <= languageFileLimit[name]! else { throw .fileTooLarge(name) }
        guard let data = try? Data(contentsOf: url) else { throw missing }
        return data
    }

    // MARK: Install

    func inspectLanguage(_ folder: URL, _ m: PluginManifest) throws -> PluginCandidate {
        var st = stat()
        if lstat(folder.path, &st) == 0, st.st_mode & S_IFMT == S_IFLNK { throw PluginError.symlinkInPlugin(".") }
        let (manifest, _) = try Self.readLanguage(folder)
        if builtinIDs.contains(m.id) { throw PluginError.builtinConflict(m.id) }
        // Quarantine does not matter: there is no code.
        return PluginCandidate(folder: folder, manifest: manifest, quarantined: false, replaces: installedID(m.id))
    }

    /// Copies the contents of the two files, whatever else is in the folder: no attributes, no permission to execute.
    func installLanguage(_ candidate: PluginCandidate) throws -> PluginRecord {
        let fm = FileManager.default
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            for name in [Self.manifestFile, Self.stringsFile] {
                try Self.data(name, in: candidate.folder).write(to: staging.appendingPathComponent(name))
            }
        } catch let e as PluginError { throw e } catch { throw PluginError.copyFailed(error.localizedDescription) }
        // The folder may have changed since it was inspected: the copy is what counts.
        var candidate = candidate
        candidate.manifest = try Self.readLanguage(staging).0
        if builtinIDs.contains(candidate.manifest.id) { throw PluginError.builtinConflict(candidate.manifest.id) }
        return try adopt(staging, candidate)
    }
}
