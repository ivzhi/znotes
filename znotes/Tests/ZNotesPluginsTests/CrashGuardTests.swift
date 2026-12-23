import Darwin
import XCTest
import ZNotesCrashGuard
@testable import ZNotesPlugins

/// Attribution of a crash to a plugin by address (the signal handler's logic, without crashing). The crash paths
/// themselves are E2E (CrashGuardE2ETests).
final class CrashGuardTests: PluginTestCase {
    private func fixtureAddress(_ folder: URL) throws -> UInt {
        let h = try XCTUnwrap(dlopen(folder.appendingPathComponent("libfixture.dylib").path, RTLD_NOW | RTLD_NOLOAD))
        return UInt(bitPattern: try XCTUnwrap(dlsym(h, "fixture_log")))
    }

    func testLoadedPluginImageIsAttributedToItsSlot() throws {
        let (inst, dir) = try enableFixture()
        XCTAssertNotEqual(inst.slot, 0)
        XCTAssertEqual(zcg_slot_of_address(try fixtureAddress(dir)), inst.slot)
        let libSystem = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "dlopen")) // RTLD_DEFAULT
        XCTAssertEqual(zcg_slot_of_address(UInt(bitPattern: libSystem)), 0, "libSystem is not a plugin")
        XCTAssertEqual(CrashGuard.slot(inst.id), inst.slot, "one slot per plugin id")
    }

    /// A frame-pointer chain on a fake stack: [prev fp, return address] pairs going up.
    private func attribute(returnAt depth: Int?, frames: Int, address: UInt, brokenAt: Int? = nil) -> UInt32 {
        let words = 2 * (frames + 1)
        let stack = UnsafeMutablePointer<UInt>.allocate(capacity: words)
        defer { stack.deallocate() }
        let base = UInt(bitPattern: stack)
        for i in 0..<frames {
            let next = base + UInt(2 * (i + 1) * MemoryLayout<UInt>.size)
            stack[2 * i] = brokenAt == i ? base : next // a non-monotonic link ends the walk
            stack[2 * i + 1] = depth == i ? address : 0x1000 + UInt(i)
        }
        stack[2 * frames] = 0
        stack[2 * frames + 1] = 0
        return zcg_attribute(0x10, 0x20, base, base, base + UInt(words * MemoryLayout<UInt>.size))
    }

    func testFrameWalkFindsThePluginWithinTheDepthLimit() throws {
        let (inst, dir) = try enableFixture()
        let addr = try fixtureAddress(dir)
        XCTAssertEqual(attribute(returnAt: 3, frames: 10, address: addr), inst.slot, "abort() <- … <- plugin code")
        XCTAssertEqual(attribute(returnAt: Int(ZCG_MAX_FRAMES) - 1, frames: 40, address: addr), inst.slot)
        XCTAssertEqual(attribute(returnAt: Int(ZCG_MAX_FRAMES) + 2, frames: 40, address: addr), 0, "deeper than the limit")
        XCTAssertEqual(attribute(returnAt: 5, frames: 10, address: addr, brokenAt: 2), 0, "a broken chain ends the walk")
        XCTAssertEqual(attribute(returnAt: nil, frames: 10, address: addr), 0)
        XCTAssertEqual(zcg_attribute(UInt(addr), 0, 0, 0, 0), inst.slot, "the PC itself is in the plugin")
        XCTAssertEqual(zcg_attribute(0x10, UInt(addr), 0, 0, 0), inst.slot, "a leaf function: LR is in the plugin")
    }

    func testMarksNestAndRestore() {
        let before = zcg_current()
        let s = CrashGuard.slot("dev.znotes.marks")
        CrashGuard.plugin(s) {
            XCTAssertEqual(zcg_current(), s)
            CrashGuard.host(caller: s) { XCTAssertEqual(zcg_current(), ZCG_HOST) }
            XCTAssertEqual(zcg_current(), s, "back to the plugin after the host function")
        }
        XCTAssertEqual(zcg_current(), before)
    }

    // IVZH-55, criterion 7: host → plugin → host restores the caller; plugin memory is under the innermost caller.
    func testCallerNestsAndPluginMemoryUsesIt() {
        let a = CrashGuard.slot("dev.znotes.caller-a"), b = CrashGuard.slot("dev.znotes.caller-b")
        let (mark, caller) = (zcg_current(), zcg_caller())
        CrashGuard.pluginMemory { XCTAssertEqual(zcg_current(), mark, "outside a host function nothing changes") }
        CrashGuard.plugin(a) {
            CrashGuard.pluginMemory { XCTAssertEqual(zcg_current(), a, "inside plugin code nothing changes") }
            CrashGuard.host(caller: a) {
                XCTAssertEqual(zcg_caller(), a)
                CrashGuard.pluginMemory { XCTAssertEqual(zcg_current(), a) }
                XCTAssertEqual(zcg_current(), ZCG_HOST, "back to HOST after the plugin's memory")
                CrashGuard.plugin(b) {
                    CrashGuard.host(caller: b) {
                        XCTAssertEqual(zcg_caller(), b)
                        CrashGuard.pluginMemory {
                            XCTAssertEqual(zcg_current(), b)
                            CrashGuard.pluginMemory { XCTAssertEqual(zcg_current(), b, "nested helpers keep the mark") }
                        }
                    }
                }
                XCTAssertEqual(zcg_caller(), a, "the outer caller is restored")
                XCTAssertEqual(zcg_current(), ZCG_HOST)
                CrashGuard.pluginMemory { XCTAssertEqual(zcg_current(), a) }
            }
            // A host function without a known caller (stale handle): no mark in the window, the frame walk decides.
            CrashGuard.host(caller: 0) { CrashGuard.pluginMemory { XCTAssertEqual(zcg_current(), ZCG_NONE) } }
        }
        XCTAssertEqual(zcg_current(), mark)
        XCTAssertEqual(zcg_caller(), caller)
    }

    // MARK: The state file across runs (IVZH-55, criterion 7)
    //
    // A "run" opens the file, reads the previous culprit and starts its record; `zcg_close` then ends it as a crash
    // would: the marks stay in the file as they are.

    private func file() -> URL { root.appendingPathComponent("inflight-\(UUID().uuidString)") }

    private func run(_ path: URL, crash: (mark: UInt32, caller: UInt32)? = nil, file: StaticString = #filePath,
                     line: UInt = #line) -> CrashGuard.Culprit? {
        zcg_close() // the test process may already have its own file open
        XCTAssertEqual(zcg_open(path.path), 0, file: file, line: line)
        let culprit = CrashGuard.readPreviousCulprit()
        zcg_reset()
        let mark = zcg_enter(crash?.mark ?? ZCG_NONE)
        let caller = zcg_set_caller(crash?.caller ?? 0)
        zcg_close()
        zcg_set_caller(caller)
        zcg_leave(mark)
        return culprit
    }

    private func hostCrash(_ slot: UInt32) -> (mark: UInt32, caller: UInt32) { (ZCG_HOST, slot) }

    func testHostCrashInCallsFromOnePluginTwiceInARowIsBlamedOnIt() {
        let a = CrashGuard.slot("dev.znotes.twice-a"), path = file()
        XCTAssertNil(run(path, crash: hostCrash(a)), "a new file")
        XCTAssertNil(run(path, crash: hostCrash(a)), "one host crash blames nobody")
        XCTAssertEqual(run(path, crash: hostCrash(a)), .init(id: "dev.znotes.twice-a", kind: .hostTwice))
        XCTAssertNil(run(path, crash: hostCrash(a)), "the count starts over after the plugin is blamed")
        XCTAssertEqual(run(path), .init(id: "dev.znotes.twice-a", kind: .hostTwice))
        XCTAssertNil(run(path))
    }

    func testHostCrashesSeparatedOrFromDifferentPluginsBlameNobody() {
        let a = CrashGuard.slot("dev.znotes.sep-a"), b = CrashGuard.slot("dev.znotes.sep-b"), path = file()
        XCTAssertNil(run(path, crash: hostCrash(a)))
        XCTAssertNil(run(path), "suspect a")
        XCTAssertNil(run(path, crash: hostCrash(a)), "a clean run cleared the suspect")
        XCTAssertNil(run(path, crash: hostCrash(b)), "suspect a")
        XCTAssertNil(run(path, crash: (ZCG_HOST, 0)), "suspect b, not a")
        XCTAssertNil(run(path, crash: hostCrash(b)), "no caller: no suspect")
        XCTAssertNil(run(path, crash: (a, 0)), "suspect b")
        XCTAssertEqual(run(path), .init(id: "dev.znotes.sep-a", kind: .plugin), "a crash in the plugin's own mark")
    }

    /// Bytes of a version-2 state file: magic, version, current, blamed, caller, reserved, suspect[128], ids[120][128].
    private func stateFile(version: UInt32, blamed: UInt32, id: String) -> Data {
        var d = Data(count: 16384)
        func put(_ v: UInt32, at o: Int) { withUnsafeBytes(of: v.littleEndian) { d.replaceSubrange(o..<o + 4, with: $0) } }
        put(0x3147_435A, at: 0)
        put(version, at: 4)
        put(blamed, at: 12)
        d.replaceSubrange(152..<152 + id.utf8.count, with: Array(id.utf8))
        return d
    }

    func testFileOfAnotherVersionBlamesNobodyAndStartsOver() throws {
        let path = file()
        try stateFile(version: 2, blamed: 1, id: "dev.znotes.v").write(to: path)
        XCTAssertEqual(run(path), .init(id: "dev.znotes.v", kind: .plugin), "control: the same bytes as version 2")
        for version: UInt32 in [1, 3, 0xFFFF_FFFF] {
            try stateFile(version: version, blamed: 1, id: "dev.znotes.v").write(to: path)
            XCTAssertNil(run(path), "version \(version)")
            let bytes = try Data(contentsOf: path)
            XCTAssertEqual(bytes[4], 2, "the file is rewritten as version 2")
            XCTAssertNil(run(path), "and the run after it is a normal one")
        }
        // A short or empty file (e.g. from an older build that never wrote it) is not a culprit either.
        try Data().write(to: path)
        XCTAssertNil(run(path))
    }
}
