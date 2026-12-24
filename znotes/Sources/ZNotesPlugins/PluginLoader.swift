import Darwin
import Foundation
import ZNotesPluginABI

/// Opens a plugin library after checking its manifest, then checks the exported version symbols.
///
/// `dlclose` is never called: Rust and Swift images are not safe to unload. Re-enabling the same installation
/// reuses the loaded image; a reinstall lives in a new directory and gets a new image.
public enum PluginLoader {
    public struct Library {
        public let path: String
        public let entry: ZnEntryV1Fn
        public let handle: UnsafeMutableRawPointer
    }

    /// Number of `dlopen` calls (tests check that an incompatible manifest never reaches it).
    public private(set) static var dlopenCount = 0
    public static let hostDraftRevision = UInt32(ZN_ABI_DRAFT_REVISION)

    /// `slot`: CrashGuard slot of the plugin; `dlopen` (static initializers) and the version functions run under its mark.
    public static func load(folder: URL, manifest m: PluginManifest, slot: UInt32 = 0) throws -> Library {
        // First check: the manifest. A mismatch never opens the library, so no foreign code runs.
        guard m.apiVersion == ManifestValidator.hostAPIVersion else {
            throw PluginError.incompatibleAPI(plugin: m.apiVersion, host: ManifestValidator.hostAPIVersion)
        }
        let path = folder.appendingPathComponent(m.library).path
        guard FileManager.default.fileExists(atPath: path) else { throw PluginError.libraryMissing(m.library) }
        dlopenCount += 1
        guard let h = CrashGuard.plugin(slot, { dlopen(path, RTLD_NOW | RTLD_LOCAL) }) else {
            guard let reason = dlerror() else { throw PluginError.dlopenFailedWithoutReason }
            throw PluginError.dlopenFailed(Self.shortDlerror(String(cString: reason)))
        }
        func sym(_ name: String) -> UnsafeMutableRawPointer? { dlsym(h, name) }
        guard let v = sym("znotes_plugin_abi_version") else { throw PluginError.missingSymbol("znotes_plugin_abi_version") }
        // Crashes outside marked calls (plugin threads, timers AppKit fires) are attributed by this image's address range.
        if slot != 0 { CrashGuard.addImage(slot: slot, address: UnsafeRawPointer(v)) }
        let version = CrashGuard.plugin(slot) { unsafeBitCast(v, to: ZnAbiVersionFn.self)() }
        guard version == UInt32(m.apiVersion) else { throw PluginError.abiVersionMismatch(symbol: version, manifest: m.apiVersion) }
        guard let d = sym("znotes_plugin_abi_draft_revision") else { throw PluginError.missingSymbol("znotes_plugin_abi_draft_revision") }
        let rev = CrashGuard.plugin(slot) { unsafeBitCast(d, to: ZnAbiDraftRevisionFn.self)() }
        guard rev == hostDraftRevision else { throw PluginError.draftRevisionMismatch(plugin: rev, host: hostDraftRevision) }
        guard let e = sym("znotes_plugin_entry_v1") else { throw PluginError.missingSymbol("znotes_plugin_entry_v1") }
        return Library(path: path, entry: unsafeBitCast(e, to: ZnEntryV1Fn.self), handle: h)
    }

    /// dyld lists every path it tried; the first reason is enough for the user (the full text goes to the log).
    static func shortDlerror(_ full: String) -> String {
        NSLog("znotes plugin dlopen: %@", full)
        if let open = full.range(of: "' (") {
            var depth = 1, end = open.upperBound
            while end < full.endIndex {
                if full[end] == "(" { depth += 1 } else if full[end] == ")" { depth -= 1; if depth == 0 { break } }
                end = full.index(after: end)
            }
            var reason = String(full[open.upperBound..<end])
            if let sig = reason.range(of: "' not valid for use in process: ") { reason = "code signature not valid for use in process: " + reason[sig.upperBound...] }
            return reason
        }
        return full.count > 300 ? String(full.prefix(300)) + "…" : full
    }

}
