//! Is a text one of Structurizr DSL? Files `.dsl` and blocks `dsl` belong to many languages, so their name is not enough:
//! the first statement has to be `workspace`. The plugin asks that; the program that draws takes only `is_remark`
//! from here.

/// How much of a text is looked at, in bytes: a foreign file may be of any size.
pub const LOOKED_AT: usize = 64 << 10;

/// What may stand before `workspace`. The program that draws has something to say about some of them.
const BEFORE: [&str; 5] = ["!const", "!constant", "!var", "!identifiers", "!impliedrelationships"];
/// A text of many lines stands between two of them.
const MARK: &str = "\"\"\"";

pub fn is_remark(line: &str) -> bool {
    let line = line.trim_start();
    line.starts_with("//") || line.starts_with('#')
}

/// Nothing is an error here: a remark or a text without an end is a text without `workspace`.
pub fn is_structurizr(text: &str) -> bool {
    let mut end = text.len().min(LOOKED_AT);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    let text = text[..end].trim_start_matches('\u{feff}');
    let mut lines = text.split('\n').flat_map(|l| l.strip_suffix('\r').unwrap_or(l).split('\r'));
    while let Some(whole) = lines.next() {
        let line = whole.trim();
        if line.is_empty() || is_remark(line) {
            continue;
        }
        if line.starts_with("/*") {
            if !line.ends_with("*/") && !lines.any(|l| l.trim_end().ends_with("*/")) {
                return false;
            }
            continue;
        }
        let word = line.split(|c: char| c.is_whitespace() || c == '{').next().unwrap_or("").to_ascii_lowercase();
        if !BEFORE.contains(&word.as_str()) {
            return word == "workspace";
        }
        let mut last = whole;
        while last.ends_with('\\') {
            // The line goes on.
            let Some(next) = lines.next() else { return false };
            last = next;
        }
        if last.ends_with(MARK) && !lines.any(|l| l.ends_with(MARK)) {
            return false;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_workspace_comes_first() {
        for text in [
            "workspace {\n}",
            "workspace",
            "\u{feff}\r\n\r\n  WorkSpace \"Name\" {\r\n}",
            "workspace{",
            "workspace extends base.dsl {",
            "// a\n# b\n\n/* c */\n/* d\nworkspac\n e */\nworkspace {",
            "!const A \"b\"\n!constant C d\n!var E f\n!identifiers hierarchical\n!impliedRelationships false\nworkspace {",
            "!const A \\\n  b\nworkspace {",
            "!const A \\\r\n  b\r\nworkspace {",
            "// a\rworkspace {",
            "!const A \"\"\"\n  not a statement\n  \"\"\"\nworkspace {",
            "# \\\nworkspace {",
        ] {
            assert!(is_structurizr(text), "{text}");
        }
    }

    #[test]
    fn other_texts_stay_what_they_are() {
        for text in [
            "",
            " \n\n",
            "workspaces {",
            "workspace_id = 1",
            "a workspace {",
            "my = workspace {",
            "model {\n}\nworkspace {",
            "!include a.dsl\nworkspace {",
            // Without an end.
            "/* workspace {",
            "/* a\nworkspace {",
            "!const A \"\"\"\nworkspace {",
            "!const A \\",
            // ACPI, a dictionary of Lingvo, a job of Jenkins.
            "DefinitionBlock (\"\", \"DSDT\", 2, \"A\", \"B\", 0x1)\n{\n    Scope (\\_SB) {}\n}\n",
            "/*\n * Intel ACPI Component Architecture\n */\nDefinitionBlock (\"\", \"SSDT\", 1, \"\", \"\", 0)\n",
            "#NAME \"Слова\"\n#INDEX_LANGUAGE \"English\"\n\nabandon\n\t[m1]покидать[/m]\n",
            "job('a') {\n  customWorkspace('b')\n}\n",
        ] {
            assert!(!is_structurizr(text), "{text}");
        }
    }

    #[test]
    fn only_the_start_is_looked_at() {
        let after = |length: usize| format!("{}\nworkspace {{", "я".repeat(length / 2).replacen('я', "//", 1));
        assert!(is_structurizr(&after(LOOKED_AT - 100)));
        assert!(!is_structurizr(&after(LOOKED_AT)));
        // The end falls into a character.
        for shift in 0..4 {
            assert!(!is_structurizr(&(" ".repeat(shift) + &"😀".repeat(LOOKED_AT))));
        }
        assert!(!is_structurizr(&("/*".to_string() + &"\n".repeat(20 << 20))));
    }
}
