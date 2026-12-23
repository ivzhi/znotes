import Foundation

public enum TokenKind: Sendable, Equatable { case keyword, string, comment, number }

public struct Token: Equatable, Sendable {
    public var range: NSRange
    public var kind: TokenKind
}

/// Minimal language description for keyword/string/comment/number highlighting.
public struct SyntaxLanguage: Sendable {
    public var name: String
    public var keywords: Set<String>
    public var lineComment: String?
    public var blockComment: (open: String, close: String)?
    public var quotes: Set<unichar>

    static func words(_ s: String) -> Set<String> { Set(s.split(separator: " ").map(String.init)) }

    static let cLike = "if else for while do switch case default break continue return goto struct union enum typedef static const extern void int char long short unsigned signed float double bool true false sizeof volatile inline auto register NULL"

    public static let all: [String: SyntaxLanguage] = {
        var m: [String: SyntaxLanguage] = [:]
        func add(_ l: SyntaxLanguage, _ exts: String) { for e in exts.split(separator: " ") { m[String(e)] = l } }
        let dq: Set<unichar> = [0x22], dsq: Set<unichar> = [0x22, 0x27], all: Set<unichar> = [0x22, 0x27, 0x60]
        add(SyntaxLanguage(name: "Swift", keywords: words("import let var func class struct enum protocol extension if else guard for in while repeat return switch case default break continue throw throws try catch do defer as is nil true false self Self super init deinit public private fileprivate internal open static final override mutating inout some any where typealias associatedtype async await weak unowned lazy"),
                           lineComment: "//", blockComment: ("/*", "*/"), quotes: dq), "swift")
        add(SyntaxLanguage(name: "C", keywords: words(cLike + " class public private protected virtual template typename namespace using new delete this nullptr operator try catch throw constexpr override final @interface @implementation @end @property self nil YES NO"),
                           lineComment: "//", blockComment: ("/*", "*/"), quotes: dsq), "c h cc cpp cxx hpp hh m mm")
        add(SyntaxLanguage(name: "JavaScript", keywords: words("var let const function return if else for while do switch case default break continue new delete typeof instanceof in of class extends super this null undefined true false try catch finally throw async await yield import export from as interface type enum implements public private protected readonly static"),
                           lineComment: "//", blockComment: ("/*", "*/"), quotes: all), "js jsx mjs cjs ts tsx")
        add(SyntaxLanguage(name: "Python", keywords: words("def class return if elif else for while in not and or is None True False import from as with try except finally raise pass break continue lambda yield global nonlocal async await assert del"),
                           lineComment: "#", blockComment: nil, quotes: dsq), "py pyw")
        add(SyntaxLanguage(name: "Rust", keywords: words("fn let mut const static struct enum impl trait pub use mod crate self Self super if else match for while loop in return break continue as ref move unsafe extern where type dyn async await true false Some None Ok Err"),
                           lineComment: "//", blockComment: ("/*", "*/"), quotes: dq), "rs")
        add(SyntaxLanguage(name: "Go", keywords: words("package import func var const type struct interface map chan if else for range switch case default break continue return go defer select fallthrough goto nil true false"),
                           lineComment: "//", blockComment: ("/*", "*/"), quotes: all), "go")
        add(SyntaxLanguage(name: "Java", keywords: words("class interface enum extends implements public private protected static final abstract void int long short byte char boolean float double if else for while do switch case default break continue return new this super null true false try catch finally throw throws import package val var fun object when is in"),
                           lineComment: "//", blockComment: ("/*", "*/"), quotes: dsq), "java kt kts")
        add(SyntaxLanguage(name: "Shell", keywords: words("if then else elif fi for while until do done case esac in function return export local readonly echo exit set unset source"),
                           lineComment: "#", blockComment: nil, quotes: dsq), "sh bash zsh fish")
        add(SyntaxLanguage(name: "JSON", keywords: words("true false null"), lineComment: nil, blockComment: nil, quotes: dq), "json")
        add(SyntaxLanguage(name: "YAML", keywords: words("true false null yes no"), lineComment: "#", blockComment: nil, quotes: dsq), "yml yaml toml")
        return m
    }()

    public static func forExtension(_ ext: String) -> SyntaxLanguage? { all[ext.lowercased()] }
}

/// Tokenizes a range of text line by line. Block comments opened before the range are detected by looking back
/// a bounded distance, which is enough for basic highlighting of the visible part of a file.
public struct SyntaxHighlighter {
    public let language: SyntaxLanguage

    public init(language: SyntaxLanguage) { self.language = language }

    public func tokens(in s: NSString, range: NSRange) -> [Token] {
        let r = NSRange(location: range.location, length: min(range.length, s.length - range.location))
        guard r.length > 0 else { return [] }
        let chars = [unichar](unsafeUninitializedCapacity: r.length) { buf, n in
            s.getCharacters(buf.baseAddress!, range: r)
            n = r.length
        }
        var out: [Token] = []
        var i = 0
        let n = chars.count
        func at(_ k: Int) -> unichar { k < n ? chars[k] : 0 }
        func matches(_ lit: [unichar], _ k: Int) -> Bool {
            guard k + lit.count <= n else { return false }
            for (j, c) in lit.enumerated() where chars[k + j] != c { return false }
            return true
        }
        let line = language.lineComment.map { Array($0.utf16) }
        let bOpen = language.blockComment.map { Array($0.open.utf16) }
        let bClose = language.blockComment.map { Array($0.close.utf16) }
        func emit(_ a: Int, _ b: Int, _ k: TokenKind) { out.append(Token(range: NSRange(location: r.location + a, length: b - a), kind: k)) }

        // Inside a block comment that started before the range?
        if let o = language.blockComment {
            let back = max(0, r.location - 20_000)
            let before = s.range(of: o.open, options: .backwards, range: NSRange(location: back, length: r.location - back))
            if before.location != NSNotFound {
                let after = NSMaxRange(before)
                let closed = s.range(of: o.close, options: [], range: NSRange(location: after, length: r.location - after))
                if closed.location == NSNotFound {
                    let end = s.range(of: o.close, options: [], range: r)
                    let stop = end.location == NSNotFound ? n : NSMaxRange(end) - r.location
                    emit(0, stop, .comment)
                    i = stop
                }
            }
        }
        while i < n {
            let c = chars[i]
            if let bOpen, let bClose, matches(bOpen, i) {
                var k = i + bOpen.count
                while k < n, !matches(bClose, k) { k += 1 }
                k = min(n, k + bClose.count)
                emit(i, k, .comment); i = k; continue
            }
            if let line, matches(line, i) {
                var k = i
                while k < n, chars[k] != 0x0A { k += 1 }
                emit(i, k, .comment); i = k; continue
            }
            if language.quotes.contains(c) {
                var k = i + 1
                while k < n, chars[k] != c, chars[k] != 0x0A {
                    if chars[k] == 0x5C { k += 1 }
                    k += 1
                }
                k = min(n, k + 1)
                emit(i, k, .string); i = k; continue
            }
            if Self.isDigit(c), i == 0 || !Self.isIdent(at(i - 1)) {
                var k = i + 1
                while k < n, Self.isIdent(chars[k]) || chars[k] == 0x2E { k += 1 }
                emit(i, k, .number); i = k; continue
            }
            if Self.isIdentStart(c) {
                var k = i + 1
                while k < n, Self.isIdent(chars[k]) { k += 1 }
                if k - i <= 16, language.keywords.contains(String(utf16CodeUnits: Array(chars[i..<k]), count: k - i)) {
                    emit(i, k, .keyword)
                }
                i = k; continue
            }
            i += 1
        }
        return out
    }

    static func isDigit(_ c: unichar) -> Bool { c >= 0x30 && c <= 0x39 }
    static func isIdentStart(_ c: unichar) -> Bool {
        (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F || c == 0x40 || c > 0x7F
    }
    static func isIdent(_ c: unichar) -> Bool { isIdentStart(c) || isDigit(c) }
}
