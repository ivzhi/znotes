import XCTest
@testable import ZNotesPlugins

final class LoaderMessageTests: XCTestCase {
    /// Library validation refusal as dyld reports it (one entry per tried path), shortened for the user.
    func testDlerrorIsShortened() {
        let p = "/tmp/s/plugins/x/0.1.0-1/libx.dylib"
        let one = "'\(p)' (code signature in <FA19> '/private\(p)' not valid for use in process: mapping process and mapped file (non-platform) have different Team IDs)"
        let full = "dlopen(\(p), 0x0006): tried: \(one), '/System/Volumes/Preboot/Cryptexes/OS\(p)' (no such file), \(one)"
        XCTAssertEqual(PluginLoader.shortDlerror(full),
                       "code signature not valid for use in process: mapping process and mapped file (non-platform) have different Team IDs")
    }
}
