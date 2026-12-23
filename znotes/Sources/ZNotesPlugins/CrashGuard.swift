import Darwin
import Foundation
import ZNotesCrashGuard

/// Swift side of CrashGuard (`ZNotesCrashGuard`, docs/plugins/api.md «Защита от сбоев»).
///
/// The main thread marks every call into plugin code with the plugin's slot and every host function called from
/// a plugin with `HOST` (and the caller's slot); while the host touches the plugin's memory, the mark is the caller's
/// slot again. The marks live in `plugins/inflight` (mapped `MAP_SHARED`) and survive a crash. The next launch reads
/// the culprit before loading plugins.
public enum CrashGuard {
    /// Who the previous run is blamed on.
    public struct Culprit: Equatable, Sendable {
        public enum Kind: Sendable {
            /// The previous run crashed in the plugin's code or while the host read or wrote the plugin's memory.
            case plugin
            /// The last two runs crashed in the host inside a call from this plugin.
            case hostTwice
        }
        public let id: String
        public let kind: Kind
    }

    /// The previous run's culprit, once the file is opened (nil: nobody).
    public private(set) static var previousCulprit: Culprit?
    public private(set) static var isLive = false

    /// Opens `<plugins>/inflight`, reads who crashed the previous run, starts a fresh record for this run and installs
    /// the signal handlers. Only the first call per process does anything. Returns the previous culprit.
    @discardableResult
    public static func start(pluginsDirectory: URL) -> Culprit? {
        guard !isLive else { return previousCulprit }
        isLive = true
        try? FileManager.default.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let path = pluginsDirectory.appendingPathComponent("inflight").path
        if zcg_open(path) == 0 {
            previousCulprit = readPreviousCulprit()
            zcg_reset()
        } else {
            // Marks stay in memory: this run works, but a crash in it is not attributed at the next launch.
            NSLog("znotes: CrashGuard cannot open %@ (errno %d); crashes of plugins are not tracked in this run", path, errno)
        }
        zcg_install()
        return previousCulprit
    }

    /// Decodes zcg_previous_culprit (also used by tests on a reopened file).
    static func readPreviousCulprit() -> Culprit? {
        var buf = [CChar](repeating: 0, count: Int(ZCG_ID_LEN) + 1)
        let kind: Culprit.Kind
        switch zcg_previous_culprit(&buf, buf.count) {
        case ZCG_CULPRIT_PLUGIN: kind = .plugin
        case ZCG_CULPRIT_HOST_TWICE: kind = .hostTwice
        default: return nil
        }
        return Culprit(id: String(cString: buf), kind: kind)
    }

    /// Slot of a plugin in this run (0 when the table is full: calls then run unmarked).
    static func slot(_ id: String) -> UInt32 { zcg_slot(id) }

    /// Runs plugin code under the plugin's mark (main thread only; elsewhere the signal handler attributes by address).
    @inline(__always)
    static func plugin<T>(_ slot: UInt32, _ body: () throws -> T) rethrows -> T {
        guard pthread_main_np() != 0 else { return try body() }
        let prev = zcg_enter(slot)
        defer { zcg_leave(prev) }
        return try body()
    }

    /// Host code called by the plugin in `caller` (its slot; 0 when unknown): a crash here is not the plugin's fault
    /// (no frame walk on the main thread), except inside `pluginMemory`. The caller is remembered for that and for
    /// the two-crashes rule; nested host → plugin → host calls restore both the mark and the caller.
    @inline(__always)
    static func host<T>(caller: UInt32, _ body: () throws -> T) rethrows -> T {
        guard pthread_main_np() != 0 else { return try body() }
        let prev = zcg_enter(ZCG_HOST)
        let prevCaller = zcg_set_caller(caller)
        defer {
            zcg_set_caller(prevCaller)
            zcg_leave(prev)
        }
        return try body()
    }

    /// Reads arguments of the calling plugin or writes its out-pointers: inside `host`, the mark is the caller's slot
    /// for the duration (no caller: no mark, the frame walk looks for the plugin). Outside `host` and off the main
    /// thread it changes nothing. Only memory access goes here; no other host code.
    @inline(__always)
    static func pluginMemory<T>(_ body: () throws -> T) rethrows -> T {
        guard pthread_main_np() != 0, zcg_current() == ZCG_HOST else { return try body() }
        let prev = zcg_enter(zcg_caller())
        defer { zcg_leave(prev) }
        return try body()
    }

    /// Registers the loaded image (by an address inside it) for attribution of crashes outside marked calls.
    static func addImage(slot: UInt32, address: UnsafeRawPointer) { _ = zcg_add_image(slot, address) }
}
