import XCTest
import ZNotesCore

final class TextTransformsTests: XCTestCase {
    func testRoundTrips() throws {
        for (encode, decode, plain, encoded) in [
            (TextTransform.encodeBase64, TextTransform.decodeBase64, "Привет", "0J/RgNC40LLQtdGC"),
            (.encodeURL, .decodeURL, "a b&c=я", "a%20b%26c%3D%D1%8F"),
            (.encodeURL, .decodeURL, "/?#+:~", "%2F%3F%23%2B%3A~"),
            (.encodeUnicode, .decodeUnicode, "a\\nЯ😀", #"a\n\u042f\ud83d\ude00"#),
        ] {
            XCTAssertEqual(try encode.apply(plain), encoded)
            XCTAssertEqual(try decode.apply(encoded), plain)
        }
    }

    func testVariants() throws {
        XCTAssertEqual(try TextTransform.decodeBase64.apply("8J-Y\r\ngA"), "😀")
        XCTAssertEqual(try TextTransform.decodeBase64.apply("0J_RgNC40LLQtdGC"), "Привет")
        XCTAssertEqual(try TextTransform.decodeURL.apply("a+b"), "a+b")
        XCTAssertEqual(try TextTransform.decodeUnicode.apply(#"\uD83D\uDE00"#), "😀")
    }

    func testInvalidInput() {
        for value in ["%%%", "A", "====", "YQ=", "YQ==YQ=="] {
            XCTAssertThrowsError(try TextTransform.decodeBase64.apply(value))
        }
        XCTAssertThrowsError(try TextTransform.decodeBase64.apply("/w==")) {
            XCTAssertEqual($0 as? TextTransform.Failure, .utf8)
        }
        for value in ["%", "%xx", "%FF"] {
            XCTAssertThrowsError(try TextTransform.decodeURL.apply(value))
        }
        for value in [#"\uD800"#, #"\udc00"#, #"\u12"#, #"\u0xyz"#] {
            XCTAssertThrowsError(try TextTransform.decodeUnicode.apply(value))
        }
    }
}
