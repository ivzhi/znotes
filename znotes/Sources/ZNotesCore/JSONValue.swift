import Foundation

/// Any JSON value. Round-trips unknown keys, so hand-edited parts of a file survive a rewrite.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n):
            if n.rounded() == n, abs(n) < 1e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var doubleValue: Double? { if case .number(let n) = self { return n }; return nil }
    public var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    public var objectValue: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }

    /// From a Foundation tree (`JSONSerialization` output or literals). NSNumber booleans stay booleans.
    public init(any: Any) {
        switch any {
        case is NSNull: self = .null
        case let n as NSNumber:
            self = CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool(n.boolValue) : .number(n.doubleValue)
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map { JSONValue(any: $0) })
        case let o as [String: Any]: self = .object(o.mapValues { JSONValue(any: $0) })
        default: self = .null
        }
    }

    /// Foundation form; numbers are `NSNumber` and booleans `Bool`, as `JSONSerialization` returns them.
    public var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return NSNumber(value: n)
        case .string(let s): return s
        case .array(let a): return a.map { $0.any }
        case .object(let o): return o.mapValues { $0.any }
        }
    }
}

/// Reads and writes `settings.json` as a whole, with every key the app does not know about (other sections, other plugins,
/// hand-written values). Key order is not kept: the file is written pretty-printed and sorted. `SettingsStore` does the edits.
public enum SettingsFile {
    public enum UpdateError: Error, Equatable, LocalizedError {
        /// The file exists but is not a JSON object, or cannot be read. Nothing is written.
        case notParsable(String)
        case writeFailed(String)

        public var errorDescription: String? {
            switch self {
            case .notParsable(let why): return why
            case .writeFailed(let why): return L("Не удалось записать settings.json: \(why)", "Cannot write settings.json: \(why)")
            }
        }
    }

    /// Writes a top-level section only if the file has none.
    static func addSection(_ section: String, _ value: JSONValue, at url: URL) throws {
        let root = try read(url) ?? .object([:])
        guard root[section] == nil else { return }
        try write(set(root, [section], value), to: url)
    }

    /// nil when there is no file or nothing in it.
    static func read(_ url: URL) throws -> JSONValue? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError {
            return nil
        } catch {
            throw UpdateError.notParsable(L("Не удалось прочитать settings.json: \(error.localizedDescription)",
                                            "Cannot read settings.json: \(error.localizedDescription)"))
        }
        if data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) { return nil }
        guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: data), case .object = decoded else {
            throw UpdateError.notParsable(L("В settings.json должен быть корректный объект JSON", "settings.json is not a valid JSON object"))
        }
        return decoded
    }

    static func write(_ root: JSONValue, to url: URL) throws {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try AtomicFile.write(try encoder.encode(root), to: url, fullSync: false)
        } catch {
            throw UpdateError.writeFailed(error.localizedDescription)
        }
    }

    /// Sets (or removes, with nil) the subtree at `path`, e.g. ["plugins", "dev.znotes.uppercase"].
    public static func set(_ node: JSONValue, _ path: ArraySlice<String>, _ value: JSONValue?) -> JSONValue {
        guard let key = path.first else { return value ?? .null }
        var o = node.objectValue ?? [:]
        if path.count == 1 {
            o[key] = value
        } else {
            o[key] = set(o[key] ?? .object([:]), path.dropFirst(), value)
        }
        return .object(o)
    }
}
