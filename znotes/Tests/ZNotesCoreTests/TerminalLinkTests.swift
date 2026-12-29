import Foundation
import XCTest
@testable import ZNotesCore

final class TerminalLinkTests: XCTestCase {
    private func url(_ s: String) -> URL { URL(string: s)! }

    func testWhatEachLinkDoes() {
        let home = NSHomeDirectory()
        let table: [(String, TerminalLink?)] = [
            ("https://a.example/x?y=1#z", .open(url("https://a.example/x?y=1#z"))),
            ("http://a.example", .open(url("http://a.example"))),
            ("HTTPS://a.example", .open(url("HTTPS://a.example"))),
            ("mailto:a@example.com", .open(url("mailto:a@example.com"))),
            ("https:foo", nil),
            ("https:///x", nil),
            ("file:///a%20b", .file(["/a b"])),
            ("FILE:///a", .file(["/a"])),
            ("file:/a", .file(["/a"])),
            ("file://localhost/a", .file(["/a"])),
            ("file:///a:12", .file(["/a:12", "/a"])),
            ("file://server/a", nil),
            ("file:rel", nil),
            ("/a\0b", nil),
            ("/a:12:4", .file(["/a:12:4", "/a"])),
            ("/a:12", .file(["/a:12", "/a"])),
            ("/a:b", .file(["/a:b"])),
            ("/a b/мой файл.txt", .file(["/a b/мой файл.txt"])),
            ("/a%20b", .file(["/a%20b"])),
            ("~/a", .file([home + "/a"])),
            ("~", .file([home])),
            ("~no-such-user/a", nil),
            ("src/a.swift:3", nil),
            ("../a", nil),
            ("smb://h/x", .ask(url("smb://h/x"))),
            ("ssh://h", .ask(url("ssh://h"))),
            ("vscode://file/a:1", .ask(url("vscode://file/a:1"))),
            ("no-such-scheme:x", .ask(url("no-such-scheme:x"))),
            ("", nil),
        ]
        for (link, expected) in table { XCTAssertEqual(TerminalLink(link), expected, link) }
    }

    func testLongAddressOfAnotherSchemeIsNotOpened() {
        let longest = "ssh://" + String(repeating: "a", count: 994)
        XCTAssertEqual(TerminalLink(longest), .ask(url(longest)))
        XCTAssertNil(TerminalLink(longest + "a"))
        let page = "https://a.example/" + String(repeating: "a", count: 2000)
        XCTAssertEqual(TerminalLink(page), .open(url(page)), "web pages have no limit")
    }

    /// The question shows `absoluteString`: nothing in it may change how the rest looks.
    func testAskedAddressIsPlainASCII() {
        let link = TerminalLink("ssh://h/a\u{202e}b\nc д")
        guard case .ask(let url)? = link else { return XCTFail("not asked about: \(String(describing: link))") }
        XCTAssertTrue(url.absoluteString.unicodeScalars.allSatisfy { (0x21...0x7E).contains($0.value) }, url.absoluteString)
    }
}
