import Foundation

/// A piece of code autocomplete offers by its abbreviation (FR-43…45).
///
/// The body is written with `\n` between lines and `\t` for one level of indent. `${1:text}` is a field to fill in
/// with `text` in it, `${1}` an empty one; Tab goes through them by their numbers. `$0` is where the caret ends up.
public struct Snippet: Equatable, Sendable {
    public let trigger: String
    public let body: String

    public struct Expansion: Equatable, Sendable {
        public var text: String
        /// Ranges of the fields in `text`, in the order of Tab.
        public var fields: [NSRange]
        /// Where the caret goes after the last field.
        public var end: Int

        /// The same as the source of a cell of a table: every `|` is escaped, the fields and the end move with it.
        /// Only for a text of one line.
        public func inTableCell() -> Expansion {
            func place(_ at: Int) -> Int { CellText.normalized(text, caret: at, spaceFollows: true).caret }
            let moved = fields.map { NSRange(location: place($0.location), length: place(NSMaxRange($0)) - place($0.location)) }
            return Expansion(text: CellText.normalized(text, caret: 0, spaceFollows: true).text, fields: moved, end: place(end))
        }
    }

    init(_ trigger: String, _ body: String) {
        self.trigger = trigger
        self.body = body
    }

    /// The text to insert. Every line but the first starts with `indent` (that of the line the snippet goes into), a level
    /// is `unit`. `uppercase` turns the text outside of the fields to capitals (SQL typed in capitals).
    public func expand(indent: String = "", unit: String, lineEnding: String = "\n", uppercase: Bool = false) -> Expansion {
        let source = Array(body.utf16)
        var out = "", length = 0
        var fields: [(number: Int, range: NSRange)] = []
        var end: Int?
        var literal: [unichar] = []
        func add(_ s: String) {
            out += s
            length += s.utf16.count
        }
        func flush() {
            let s = String(decoding: literal, as: UTF16.self)
            add(uppercase ? s.uppercased() : s)
            literal = []
        }
        func digit(_ i: Int) -> Int? {
            i < source.count && source[i] >= 0x30 && source[i] <= 0x39 ? Int(source[i] - 0x30) : nil
        }
        var i = 0
        while i < source.count {
            let c = source[i]
            if c == 0x24, let n = digit(i + 1) { // $0
                flush()
                if n == 0 { end = length } else { fields.append((n, NSRange(location: length, length: 0))) }
                i += 2
            } else if c == 0x24, i + 1 < source.count, source[i + 1] == 0x7B, let n = digit(i + 2),
                      let close = source[(i + 3)...].firstIndex(of: 0x7D) { // ${1:text}
                flush()
                let start = length
                let from = source[i + 3] == 0x3A ? i + 4 : i + 3
                add(String(decoding: source[from..<close], as: UTF16.self))
                fields.append((n, NSRange(location: start, length: length - start)))
                i = close + 1
            } else if c == 0x0A {
                flush()
                add(lineEnding)
                // An empty line stays empty.
                if i + 1 < source.count, source[i + 1] != 0x0A { add(indent) }
                i += 1
            } else if c == 0x09 {
                flush()
                add(unit)
                i += 1
            } else {
                literal.append(c)
                i += 1
            }
        }
        flush()
        return Expansion(text: out, fields: fields.sorted { $0.number < $1.number }.map(\.range), end: end ?? length)
    }

    /// The snippets of a language (`SyntaxLanguage.id`), none for most.
    public static func all(for language: String) -> [Snippet] { table[language] ?? [] }

    public static var languages: [String] { table.keys.sorted() }

    private static let javaScript: [Snippet] = [
        Snippet("function", "function ${1:name}(${2:args}) {\n\t$0\n}"),
        Snippet("arrow", "const ${1:name} = (${2:args}) => {\n\t$0\n};"),
        Snippet("if", "if (${1:condition}) {\n\t$0\n}"),
        Snippet("ifelse", "if (${1:condition}) {\n\t${2}\n} else {\n\t$0\n}"),
        Snippet("for", "for (let i = ${1:0}; i < ${2:count}; i++) {\n\t$0\n}"),
        Snippet("forof", "for (const ${1:item} of ${2:items}) {\n\t$0\n}"),
        Snippet("while", "while (${1:condition}) {\n\t$0\n}"),
        Snippet("trycatch", "try {\n\t${1}\n} catch (${2:error}) {\n\t$0\n}"),
        Snippet("class", "class ${1:Name} {\n\tconstructor(${2:args}) {\n\t\t$0\n\t}\n}"),
        Snippet("import", "import { ${1:name} } from \"${2:module}\";$0"),
    ]

    private static let table: [String: [Snippet]] = [
        "html": [
            Snippet("html", "<!DOCTYPE html>\n<html lang=\"${1:en}\">\n<head>\n\t<meta charset=\"utf-8\">\n\t<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n\t<title>${2:Title}</title>\n</head>\n<body>\n\t$0\n</body>\n</html>"),
            Snippet("link", "<a href=\"${1:url}\">${2:text}</a>$0"),
            Snippet("img", "<img src=\"${1:image.png}\" alt=\"${2:description}\">$0"),
            Snippet("ul", "<ul>\n\t<li>${1:item}</li>\n\t<li>$0</li>\n</ul>"),
            Snippet("table", "<table>\n\t<tr>\n\t\t<th>${1:header}</th>\n\t</tr>\n\t<tr>\n\t\t<td>${2:cell}</td>\n\t</tr>\n</table>$0"),
            Snippet("form", "<form action=\"${1:url}\" method=\"${2:post}\">\n\t<input type=\"${3:text}\" name=\"${4:name}\">\n\t<button type=\"submit\">${5:Send}</button>\n</form>$0"),
            Snippet("script", "<script>\n\t$0\n</script>"),
            Snippet("style", "<style>\n\t$0\n</style>"),
        ],
        "javascript": javaScript,
        "typescript": javaScript + [
            Snippet("interface", "interface ${1:Name} {\n\t${2:field}: ${3:string};$0\n}"),
            Snippet("type", "type ${1:Name} = ${2:string};$0"),
            Snippet("enum", "enum ${1:Name} {\n\t${2:Value},$0\n}"),
        ],
        "rust": [
            Snippet("fn", "fn ${1:name}(${2}) {\n\t$0\n}"),
            Snippet("struct", "struct ${1:Name} {\n\t${2:field}: ${3:i32},$0\n}"),
            Snippet("enum", "enum ${1:Name} {\n\t${2:Variant},$0\n}"),
            Snippet("impl", "impl ${1:Name} {\n\t$0\n}"),
            Snippet("match", "match ${1:value} {\n\t${2:Some(x)} => ${3:x},\n\t_ => ${4:0},$0\n}"),
            Snippet("iflet", "if let Some(${1:value}) = ${2:option} {\n\t$0\n}"),
            Snippet("for", "for ${1:item} in ${2:items} {\n\t$0\n}"),
            Snippet("modtest", "#[cfg(test)]\nmod tests {\n\tuse super::*;\n\n\t#[test]\n\tfn ${1:it_works}() {\n\t\t$0\n\t}\n}"),
        ],
        "go": [
            Snippet("func", "func ${1:name}(${2}) {\n\t$0\n}"),
            Snippet("meth", "func (${1:r} *${2:Type}) ${3:name}(${4}) {\n\t$0\n}"),
            Snippet("iferr", "if err != nil {\n\t${1:return err}\n}$0"),
            Snippet("for", "for i := ${1:0}; i < ${2:n}; i++ {\n\t$0\n}"),
            Snippet("forr", "for ${1:_}, ${2:value} := range ${3:items} {\n\t$0\n}"),
            Snippet("switch", "switch ${1:value} {\ncase ${2:option}:\n\t$0\n}"),
            Snippet("struct", "type ${1:Name} struct {\n\t${2:Field} ${3:string}$0\n}"),
            Snippet("interface", "type ${1:Name} interface {\n\t${2:Method}()$0\n}"),
        ],
        // A block of Python cannot be empty: `pass` is in the last field.
        "python": [
            Snippet("def", "def ${1:name}(${2:args}):\n\t${3:pass}"),
            Snippet("class", "class ${1:Name}:\n\tdef __init__(self):\n\t\t${2:pass}"),
            Snippet("if", "if ${1:condition}:\n\t${2:pass}"),
            Snippet("for", "for ${1:item} in ${2:items}:\n\t${3:pass}"),
            Snippet("while", "while ${1:condition}:\n\t${2:pass}"),
            Snippet("try", "try:\n\t${1:pass}\nexcept ${2:Exception} as ${3:error}:\n\t${4:raise}"),
            Snippet("with", "with ${1:open(path)} as ${2:file}:\n\t${3:pass}"),
            Snippet("ifmain", "if __name__ == \"__main__\":\n\t${1:main()}"),
        ],
        // In small letters: typed in capitals, the whole of it is in capitals.
        "sql": [
            Snippet("select", "select ${1:columns}\nfrom ${2:table_name}\nwhere ${3:condition};$0"),
            Snippet("join", "join ${1:table_name} on ${2:left_id} = ${3:right_id}$0"),
            Snippet("insert", "insert into ${1:table_name} (${2:column_name})\nvalues (${3:value});$0"),
            Snippet("update", "update ${1:table_name}\nset ${2:column_name} = ${3:value}\nwhere ${4:condition};$0"),
            Snippet("delete", "delete from ${1:table_name}\nwhere ${2:condition};$0"),
            Snippet("create", "create table ${1:table_name} (\n\t${2:id} ${3:integer} primary key$0\n);"),
        ],
    ]
}
