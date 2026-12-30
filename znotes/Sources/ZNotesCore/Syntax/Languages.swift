import Foundation

/// How a string literal of a language starts and ends.
public struct StringRule: Sendable {
    public var quote: String
    /// Goes on after the end of the line; otherwise an unclosed string ends there.
    public var multiline = false
    /// `\` takes the next character with it.
    public var escapes = true
    /// `${ … }` inside is code (JS templates).
    public var interpolates = false

    public init(_ quote: String, multiline: Bool = false, escapes: Bool = true, interpolates: Bool = false) {
        self.quote = quote
        self.multiline = multiline
        self.escapes = escapes
        self.interpolates = interpolates
    }
}

/// Description of a language for `SyntaxHighlighter`: mostly data; `Special` turns on the few rules that need code.
public struct SyntaxLanguage: Sendable {
    public enum Special: Sendable {
        /// Regex literals, `$` in names.
        case javaScript
        /// Characters and lifetimes, raw strings.
        case rust
        /// Tags and attributes; JS and CSS inside `<script>` and `<style>`.
        case html
    }

    /// Kept in the session: do not change.
    public var id: String
    public var name: String
    public var extensions: [String]
    public var keywords: Set<String>
    public var ignoresCase = false
    public var lineComment: String?
    public var blockComment: (open: String, close: String)?
    public var nestedComments = false
    /// A longer quote goes before a shorter one that it starts with.
    public var strings: [StringRule]
    public var special: Special?

    static func words(_ s: String) -> Set<String> { Set(s.split(separator: " ").map(String.init)) }

    private static let cComment = (open: "/*", close: "*/")
    private static let double = StringRule("\""), single = StringRule("'")

    private static let javaScriptWords = "var let const function return if else for while do switch case default break continue new delete typeof instanceof in of class extends super this null undefined true false try catch finally throw async await yield import export from as static get set void with debugger"
    private static let javaScriptStrings = [double, single, StringRule("`", multiline: true, interpolates: true)]

    static let css = SyntaxLanguage(id: "css", name: "CSS", extensions: [], keywords: [], blockComment: cComment, strings: [double, single])

    /// In the order of the menu.
    public static let all: [SyntaxLanguage] = [
        SyntaxLanguage(
            id: "c", name: "C / C++ / Objective-C", extensions: ["c", "h", "cpp", "cc", "cxx", "hpp", "m", "mm"],
            keywords: words("if else for while do switch case default break continue return goto struct union enum typedef static const extern void int char long short unsigned signed float double bool true false sizeof volatile inline auto register NULL class public private protected virtual template typename namespace using new delete this nullptr operator try catch throw constexpr override final @interface @implementation @end @property self nil YES NO"),
            lineComment: "//", blockComment: cComment, strings: [double, single]),
        SyntaxLanguage(
            id: "go", name: "Go", extensions: ["go"],
            keywords: words("package import func var const type struct interface map chan if else for range switch case default break continue return go defer select fallthrough goto nil true false"),
            lineComment: "//", blockComment: cComment, strings: [double, single, StringRule("`", multiline: true, escapes: false)]),
        SyntaxLanguage(
            id: "html", name: "HTML", extensions: ["html", "htm", "xhtml"], keywords: [], blockComment: ("<!--", "-->"),
            strings: [StringRule("\"", multiline: true, escapes: false), StringRule("'", multiline: true, escapes: false)], special: .html),
        SyntaxLanguage(
            id: "java", name: "Java / Kotlin", extensions: ["java", "kt", "kts"],
            keywords: words("class interface enum extends implements public private protected static final abstract void int long short byte char boolean float double if else for while do switch case default break continue return new this super null true false try catch finally throw throws import package val var fun object when is in"),
            lineComment: "//", blockComment: cComment, strings: [double, single]),
        SyntaxLanguage(
            id: "javascript", name: "JavaScript", extensions: ["js", "jsx", "mjs", "cjs"], keywords: words(javaScriptWords),
            lineComment: "//", blockComment: cComment, strings: javaScriptStrings, special: .javaScript),
        SyntaxLanguage(id: "json", name: "JSON", extensions: ["json"], keywords: words("true false null"), strings: [double]),
        SyntaxLanguage(
            id: "python", name: "Python", extensions: ["py", "pyw"],
            keywords: words("def class return if elif else for while in not and or is None True False import from as with try except finally raise pass break continue lambda yield global nonlocal async await assert del"),
            lineComment: "#", strings: [StringRule("\"\"\"", multiline: true), StringRule("'''", multiline: true), double, single]),
        SyntaxLanguage(
            id: "rust", name: "Rust", extensions: ["rs"],
            keywords: words("fn let mut const static struct enum impl trait pub use mod crate self Self super if else match for while loop in return break continue as ref move unsafe extern where type dyn async await true false Some None Ok Err"),
            lineComment: "//", blockComment: cComment, nestedComments: true, strings: [StringRule("\"", multiline: true)], special: .rust),
        SyntaxLanguage(
            id: "shell", name: "Shell", extensions: ["sh", "bash", "zsh", "fish"],
            keywords: words("if then else elif fi for while until do done case esac in function return export local readonly echo exit set unset source"),
            lineComment: "#", strings: [double, single]),
        SyntaxLanguage(
            id: "sql", name: "SQL", extensions: ["sql"],
            keywords: words("select from where and or not in is null as on using join inner left right full outer cross natural group by order having limit offset fetch first next rows row only distinct all any some exists between like ilike similar escape union intersect except case when then else end insert into values update set delete returning merge matched create alter drop truncate table view index sequence schema database function procedure trigger type temporary temp if replace add column rename to primary key foreign references unique check constraint default cascade restrict grant revoke with recursive over partition window asc desc nulls last begin commit rollback transaction savepoint explain analyze true false unknown cast interval materialized declare return returns language execute for each before after do nothing conflict lateral int integer smallint bigint serial bigserial decimal numeric real float double precision char varchar text boolean bool date time timestamp timestamptz uuid json jsonb blob bytea current_date current_time current_timestamp count sum avg min max coalesce"),
            ignoresCase: true, lineComment: "--", blockComment: cComment,
            // A doubled quote closes the string and opens the next one at once: the same color.
            strings: [StringRule("'", multiline: true, escapes: false), StringRule("\"", escapes: false), StringRule("`", escapes: false)]),
        SyntaxLanguage(
            id: "swift", name: "Swift", extensions: ["swift"],
            keywords: words("import let var func class struct enum protocol extension if else guard for in while repeat return switch case default break continue throw throws try catch do defer as is nil true false self Self super init deinit public private fileprivate internal open static final override mutating inout some any where typealias associatedtype async await weak unowned lazy"),
            lineComment: "//", blockComment: cComment, strings: [double]),
        SyntaxLanguage(
            id: "typescript", name: "TypeScript", extensions: ["ts", "tsx", "mts", "cts"],
            keywords: words(javaScriptWords + " interface type enum implements public private protected readonly abstract override keyof declare namespace module infer is asserts satisfies never unknown any string number boolean bigint symbol object unique accessor"),
            lineComment: "//", blockComment: cComment, strings: javaScriptStrings, special: .javaScript),
        SyntaxLanguage(
            id: "yaml", name: "YAML / TOML", extensions: ["yml", "yaml", "toml"], keywords: words("true false null yes no"),
            lineComment: "#", strings: [double, single]),
    ]

    private static let byExtension: [String: SyntaxLanguage] =
        Dictionary(uniqueKeysWithValues: all.flatMap { l in l.extensions.map { ($0, l) } })

    public static func forExtension(_ ext: String) -> SyntaxLanguage? { byExtension[ext.lowercased()] }
    /// The names people give a language after the fence of a block of code, besides its id and extensions.
    private static let aliases: [String: [String]] = [
        "c": ["c++", "h++", "objc", "obj-c", "objective-c", "objectivec"], "go": ["golang"], "html": ["xml", "svg", "xsl", "plist"], "java": ["kotlin"],
        "javascript": ["node"], "json": ["jsonc", "json5"], "python": ["python3", "py3"], "shell": ["ksh", "console", "shellsession"],
        "sql": ["mysql", "pgsql", "postgres", "postgresql", "sqlite", "plsql"],
    ]
    private static let byName: [String: SyntaxLanguage] = Dictionary((all + [css]).flatMap { l in
        ([l.id] + l.extensions + (aliases[l.id] ?? [])).map { ($0, l) }
    }, uniquingKeysWith: { first, _ in first })

    /// The language of a block of code by the name its author gave it. CSS too, which is not in the menu.
    public static func named(_ name: String) -> SyntaxLanguage? { byName[name.lowercased()] }

    public static func withID(_ id: String) -> SyntaxLanguage? { all.first { $0.id == id } }
}

/// What the user chose for a tab instead of the language of its extension.
public enum LanguageChoice: Equatable, Sendable {
    case plainText
    /// `SyntaxLanguage.id`.
    case language(String)

    /// Form in the session. An id this version does not know gives nil: the extension decides.
    public init?(token: String) {
        if token == "plain" { self = .plainText }
        else if SyntaxLanguage.withID(token) != nil { self = .language(token) }
        else { return nil }
    }

    public var token: String {
        switch self {
        case .plainText: return "plain"
        case .language(let id): return id
        }
    }

    public var language: SyntaxLanguage? {
        switch self {
        case .plainText: return nil
        case .language(let id): return .withID(id)
        }
    }
}
