import Foundation

public enum TextTransform: CaseIterable, Sendable {
    case encodeBase64, decodeBase64, encodeURL, decodeURL, encodeUnicode, decodeUnicode

    public enum Failure: Error {
        case base64, url, unicode, utf8
    }

    public func apply(_ input: String) throws -> String {
        try Task.checkCancellation()
        switch self {
        case .encodeBase64:
            return Data(input.utf8).base64EncodedString()
        case .decodeBase64:
            var bytes = [UInt8]()
            bytes.reserveCapacity(input.utf8.count)
            for byte in input.utf8 {
                switch byte {
                case 10, 13: continue
                case 45: bytes.append(43)
                case 95: bytes.append(47)
                default: bytes.append(byte)
                }
            }
            try Task.checkCancellation()
            if !bytes.contains(61) {
                while bytes.count % 4 != 0 { bytes.append(61) }
            }
            guard let data = Data(base64Encoded: Data(bytes)),
                data.base64EncodedData().elementsEqual(bytes)
            else { throw Failure.base64 }
            guard let text = String(data: data, encoding: .utf8) else { throw Failure.utf8 }
            return text
        case .encodeURL:
            let allowed = CharacterSet(
                charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            guard let result = input.addingPercentEncoding(withAllowedCharacters: allowed) else {
                throw Failure.url
            }
            return result
        case .decodeURL:
            guard let result = input.removingPercentEncoding else { throw Failure.url }
            return result
        case .encodeUnicode:
            let hex = Array("0123456789abcdef".utf8)
            var bytes = [UInt8]()
            for (index, unit) in input.utf16.enumerated() {
                if index % 16384 == 0 { try Task.checkCancellation() }
                if unit < 128 {
                    bytes.append(UInt8(unit))
                } else {
                    bytes.append(92)
                    bytes.append(117)
                    for shift in [12, 8, 4, 0] {
                        bytes.append(hex[Int(unit >> shift & 15)])
                    }
                }
            }
            return String(decoding: bytes, as: UTF8.self)
        case .decodeUnicode:
            var units = [UInt16]()
            var iterator = input.utf16.makeIterator()
            while let unit = iterator.next() {
                if units.count % 16384 == 0 { try Task.checkCancellation() }
                guard unit == 92 else {
                    units.append(unit)
                    continue
                }
                var lookahead = iterator
                guard lookahead.next() == 117 else {
                    units.append(unit)
                    continue
                }
                iterator = lookahead
                var value: UInt16 = 0
                for _ in 0..<4 {
                    guard let digit = iterator.next() else { throw Failure.unicode }
                    value <<= 4
                    switch digit {
                    case 48...57: value += digit - 48
                    case 65...70: value += digit - 55
                    case 97...102: value += digit - 87
                    default: throw Failure.unicode
                    }
                }
                units.append(value)
            }
            let text = String(decoding: units, as: UTF16.self)
            guard text.utf16.elementsEqual(units) else { throw Failure.unicode }
            return text
        }
    }
}
