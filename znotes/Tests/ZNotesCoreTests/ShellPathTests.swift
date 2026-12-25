import Foundation
import XCTest
@testable import ZNotesCore

final class ShellPathTests: XCTestCase {
    /// Names that a shell would treat specially when typed as they are.
    static let names: [String] = {
        var names = ["a b", "мой файл.txt", "a'b.txt", "a\"b.txt", "$(date).txt", "`date`", "${HOME}", "a;b.txt", "a,b.txt",
                     "a&b|c", "a<b>c", "!!", "{a,b}", "[a]", "(a)", "*", "?", "~", "#", "^", "=", "%1", "a\\b", "a\\nb",
                     "неразрывный\u{a0}пробел", "e\u{301}", " \u{301}", "👨‍👩‍👧", "  два  пробела  "]
        // Every printable ASCII character except the separator of a path, at the start of a name and inside it.
        for v in 0x20...0x7E where v != 0x2F {
            let c = String(UnicodeScalar(UInt8(v)))
            names += [c + "x", "x" + c + "y"]
        }
        return names
    }()

    func testBackslashBeforeEverySpecialASCIICharacter() {
        XCTAssertEqual(ShellPath.escape("/a b/c'd"), "/a\\ b/c\\'d")
        XCTAssertEqual(ShellPath.escape("/$(date);*~#^!{}[]\"\\"), "/\\$\\(date\\)\\;\\*\\~\\#\\^\\!\\{\\}\\[\\]\\\"\\\\")
        let plain = "/ABCxyz019_/.,:=@%+-"
        XCTAssertEqual(ShellPath.escape(plain), plain)
        XCTAssertEqual(ShellPath.escape("/мой\u{a0}файл 🙂"), "/мой\u{a0}файл\\ 🙂")
    }

    func testControlCharactersAreRefused() {
        for v in Array(0x00...0x1F) + Array(0x7F...0x9F) {
            XCTAssertNil(ShellPath.escape("/a\(UnicodeScalar(UInt8(v)))b"), "U+\(String(v, radix: 16))")
        }
    }

    func testSeveralPathsAreSeparatedBySpacesAndOneRefusedPathRefusesAll() {
        XCTAssertEqual(ShellPath.escape(["/a b", "/c"]), "/a\\ b /c")
        XCTAssertNil(ShellPath.escape(["/a", "/b\nrm -rf x", "/c"]))
    }

    func testZshReadsEveryPathAsOneName() throws { try check("/bin/zsh", ["-f"]) }
    func testBashReadsEveryPathAsOneName() throws { try check("/bin/bash", ["--norc", "--noprofile"]) }

    func testFishReadsEveryPathAsOneName() throws {
        let folders = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        guard let fish = (folders + ["/opt/homebrew/bin", "/usr/local/bin"]).map({ $0 + "/fish" })
            .first(where: FileManager.default.isExecutableFile(atPath:)) else { throw XCTSkip("fish is not installed") }
        try check(fish, ["--no-config"])
    }

    /// The shell prints its arguments; each must be the path exactly.
    private func check(_ shell: String, _ args: [String]) throws {
        let paths = Self.names.map { "/no such folder/" + $0 } + ["~", "#x"] // and at the start of a word
        let line = try XCTUnwrap(ShellPath.escape(paths))
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = args
        p.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "HOME": NSTemporaryDirectory()]
        let input = Pipe(), out = Pipe()
        p.standardInput = input
        p.standardOutput = out
        try p.run()
        // Through stdin: Process rewrites non-ASCII arguments into the decomposed form.
        input.fileHandleForWriting.write(Data(("printf '%s\\0' " + line + "\n").utf8))
        try input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let read = data.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { Array($0) }
        XCTAssertEqual(read.count, paths.count)
        // Bytes, not String equality, which ignores the normalization form.
        for (got, want) in zip(read, paths) where got != Array(want.utf8) {
            XCTFail("\(shell) read \(String(decoding: got, as: UTF8.self)) for \(want)")
        }
    }
}
