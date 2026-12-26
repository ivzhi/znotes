import XCTest

/// Another disk, in a file. exFAT: no renaming without replacing, no rights, dates to 10 ms.
struct DiskImage {
    let mount: String
    private let image: String

    init(at mount: String, format: String = "ExFAT", size: String = "10m") throws {
        self.mount = mount
        image = mount + ".dmg"
        guard Self.hdiutil("create", "-size", size, "-fs", format, "-volname", "ZNTEST", image),
              Self.hdiutil("attach", image, "-nobrowse", "-mountpoint", mount) else { throw XCTSkip("no \(format) disk image here") }
    }

    func detach() {
        _ = Self.hdiutil("detach", mount, "-force")
        unlink(image)
    }

    private static func hdiutil(_ arguments: String...) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = arguments
        (p.standardOutput, p.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
