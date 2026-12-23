import Foundation

/// A 256-entry table for an 8-bit text encoding. Every byte maps to one BMP scalar and back, so a file
/// opened in the encoding and saved without edits is identical byte for byte.
///
/// Bytes the system leaves undefined (0x98 in Windows-1251; 0x81, 0x8D, 0x8F, 0x90, 0x9D in Windows-1252)
/// map to the C1 control scalar with the same value, the same trick `TextCodec` uses for 0x98.
struct SingleByteTable: Sendable {
    private static let absent: UInt16 = 0xFFFF

    private let scalars: [UInt16]
    private let reverse: [UInt16]

    private init(scalars: [UInt16]) {
        self.scalars = scalars
        var reverse = [UInt16](repeating: Self.absent, count: 0x10000)
        for (byte, scalar) in scalars.enumerated() { reverse[Int(scalar)] = UInt16(byte) }
        self.reverse = reverse
    }

    /// Tables of all 8-bit encodings; `nil` for UTF-8 and UTF-16.
    static func table(for encoding: TextEncoding) -> SingleByteTable? { tables[encoding] }

    private static let tables: [TextEncoding: SingleByteTable] = {
        var result: [TextEncoding: SingleByteTable] = [:]
        for encoding in TextEncoding.allCases where encoding.isSingleByte {
            if let table = build(encoding.stringEncoding) { result[encoding] = table }
        }
        return result
    }()

    private static func build(_ encoding: String.Encoding) -> SingleByteTable? {
        var scalars = [UInt16]()
        var seen = Set<UInt16>()
        for byte in 0...255 {
            var scalar = UInt16(byte)
            if byte >= 0x80 {
                let units = Array((String(data: Data([UInt8(byte)]), encoding: encoding) ?? "").utf16)
                if units.count == 1 { scalar = units[0] } else if byte >= 0xA0 { return nil }
            }
            guard seen.insert(scalar).inserted, scalar != absent else { return nil }
            scalars.append(scalar)
        }
        return SingleByteTable(scalars: scalars)
    }

    func decode<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var units = [UInt16]()
        units.reserveCapacity(bytes.underestimatedCount)
        for byte in bytes { units.append(scalars[Int(byte)]) }
        return String(decoding: units, as: UTF16.self)
    }

    func byte(for scalar: Unicode.Scalar) -> UInt8? {
        guard scalar.value < 0x10000 else { return nil }
        let byte = reverse[Int(scalar.value)]
        return byte == Self.absent ? nil : UInt8(truncatingIfNeeded: byte)
    }

    /// `nil` when the text has a scalar outside the table.
    func encode(_ text: String) -> Data? {
        var bytes = [UInt8]()
        bytes.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            guard let byte = byte(for: scalar) else { return nil }
            bytes.append(byte)
        }
        return Data(bytes)
    }
}
