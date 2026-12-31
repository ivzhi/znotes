//! What a text of PlantUML includes, read without the engine.
//!
//! An address is offered to the user only if it is written in one text, so that nothing of another file, and no answer
//! of a server, can get into it or choose it. That is why values come only from the text itself, and why both branches
//! of every `!if` count. What this reader does not understand it calls uncertain: it never guesses.

use crate::diagram_wire::Language;
use crate::structurizr_scan;
use std::collections::{HashMap, HashSet};

/// Values of a name, and paths of one line.
const MOST_VALUES: usize = 16;
/// Of names inside of values of other names.
const DEEPEST: usize = 8;
/// Of a path, in bytes: macOS opens no longer ones, and addresses are shorter.
const LONGEST: usize = 1024;
/// So many bytes of paths and values are read for one text. Values may name each other many times over.
const MOST_READ: usize = 256 << 10;
/// Tokens with values in them that may be links. Each may be as long as `LONGEST`.
const MOST_FOUND: usize = 20_000;

#[derive(Debug, Default, PartialEq)]
pub struct Scan {
    /// As the engine asks for them, each once.
    pub paths: Vec<String>,
    /// Those of `paths` that `workspace extends` of Structurizr names.
    pub bases: HashSet<String>,
    /// There is a line whose path only the engine can put together.
    pub uncertain: bool,
    /// Words that the text gives a value, whatever it is: in a text that includes this one they are other words.
    pub names: HashSet<String>,
}

/// Of a path, whole ones: the engine puts values only in their places.
pub fn words(path: &str) -> impl Iterator<Item = &str> {
    path.split(|c| !is_name(c)).filter(|w| !w.is_empty())
}

/// Is there anything to look for?
pub fn includes(text: &str) -> bool {
    text.contains("!include") || (text.contains("!theme") && text.contains(" from "))
}

/// Of one text. The rest is not drawn: the same number is in assets/plantuml-glue.js.
pub const MOST_DIAGRAMS: usize = 20;

/// Diagrams of a text, as the engine is given them: each up to its end, the first with what is before it.
pub fn diagrams(text: &str) -> impl Iterator<Item = &str> {
    let sign = |line: &str, word: &str| {
        let line = line.trim_start();
        line.starts_with(['@', '\\']) && line.get(1..=word.len()).is_some_and(|w| w.eq_ignore_ascii_case(word))
    };
    let (mut at, mut from, mut lines) = (0, Some(0), text.split_inclusive(['\n', '\r']));
    let next = move || {
        let mut started = false;
        for line in lines.by_ref() {
            let start = at;
            at += line.len();
            if !started && sign(line, "start") {
                started = true;
                from = from.or(Some(start));
            } else if started && sign(line, "end") {
                return from.take().map(|f| &text[f..at]);
            }
        }
        // One without an end, or a text without any sign.
        from.take().map(|f| &text[f..])
    };
    std::iter::from_fn(next).take(MOST_DIAGRAMS)
}

/// What all diagrams of a text include. Values of one are not known in another.
pub fn scan_all(text: &str) -> Scan {
    let mut out = Scan::default();
    let mut seen = HashSet::new();
    for its in diagrams(text).map(scan) {
        out.paths.extend(its.paths.into_iter().filter(|p| seen.insert(p.clone())));
        out.uncertain |= its.uncertain;
        out.names.extend(its.names);
    }
    out
}

/// Every link that a text itself may have, with values of the same text in it. There is much that is no link: it only
/// has to be told whether an address of the engine is one of them. Whole ones, so that nothing can be added to any.
pub fn links(text: &str, language: Language) -> HashSet<String> {
    let mut out = HashSet::new();
    if language == Language::Structurizr {
        return structurizr_scan::links(text);
    }
    if language == Language::Mermaid {
        for line in text.split(['\n', '\r']).filter(|l| !l.trim_start().starts_with("%%")) {
            quoted(line).chain(line.split_whitespace()).for_each(|t| _ = out.insert(t.to_string()));
        }
        return out;
    }
    for its in diagrams(text) {
        let (mut reader, mut read) = (Reader::default(), 0);
        for line in its.split(['\n', '\r']) {
            let was_comment = reader.comment;
            reader.line(line);
            if was_comment || reader.comment || line.trim_start().starts_with('\'') {
                continue;
            }
            let line = &*without_comments(line);
            let brackets = line.split("[[").skip(1).filter_map(|t| {
                let inside = t.split("]]").next()?.trim_start_matches('[');
                inside.split(|c: char| c.is_whitespace() || c == '{').next()
            });
            // Of a macro: `$link=$home`.
            let values = line.split([',', '(', ')']).map(|t| {
                let value = t.split_once('=').filter(|t| t.0.trim_start().starts_with('$')).map_or(t, |t| t.1);
                value.trim()
            });
            for token in quoted(line).chain(brackets).chain(values).filter(|t| !t.is_empty()) {
                if reader.names.is_empty() && !token.contains('$') && token.len() <= LONGEST {
                    out.insert(token.to_string());
                } else if out.len() < MOST_FOUND {
                    out.extend(reader.expand(token, 0, &mut read).unwrap_or_default());
                }
            }
        }
    }
    out
}

/// What is between each two quotes.
fn quoted(line: &str) -> impl Iterator<Item = &str> {
    line.split('"').skip(1).step_by(2)
}

enum Value {
    Known(Vec<String>),
    /// It is computed, or has parameters.
    Unknown,
}

#[derive(Default)]
struct Reader {
    names: HashMap<String, Value>,
    /// How many `!if` and loops the line is in.
    branches: usize,
    /// In a function or a procedure, where names may be parameters.
    body: bool,
    comment: bool,
    seen: HashSet<String>,
    /// Of `MOST_READ`.
    read: usize,
    out: Scan,
}

pub fn scan(text: &str) -> Scan {
    let mut reader = Reader::default();
    text.trim_start_matches('\u{feff}').split(['\n', '\r']).for_each(|line| reader.line(line));
    reader.out
}

impl Reader {
    fn line(&mut self, line: &str) {
        if self.comment {
            self.comment = !line.contains("'/");
            return;
        }
        let line = line.trim();
        if line.starts_with("/'") && !line.contains("'/") {
            self.comment = true;
            return;
        }
        let Some(line) = without_comments(line).trim().strip_prefix('!').map(str::to_string) else { return };
        let (word, rest) = line.split_once(char::is_whitespace).unwrap_or((&line, ""));
        let rest = rest.trim();
        match word {
            "include" | "includeurl" | "include_many" | "include_once" | "includesub" => {
                // `file!2`, `file!NAME`: a part of a file.
                self.path(rest.rsplit_once('!').map_or(rest, |(file, _)| file));
            }
            "theme" => {
                if let Some((name, from)) = rest.split_once(" from ") {
                    let from = from.trim();
                    let slash = if from.ends_with('/') { "" } else { "/" };
                    self.path(&format!("{from}{slash}puml-theme-{}.puml", name.trim()));
                }
            }
            "define" | "definelong" => {
                let end = rest.find(|c: char| !is_name(c)).unwrap_or(rest.len());
                let (name, value) = rest.split_at(end);
                let plain = word == "define" && (value.is_empty() || value.starts_with(char::is_whitespace));
                self.set(name, plain.then(|| value.trim().to_string()), false);
                if value.starts_with('(') {
                    // Without brackets it stays what it is.
                    self.out.names.remove(name);
                }
            }
            "undef" if self.branches == 0 && !self.body => _ = self.names.remove(rest),
            "if" | "ifdef" | "ifndef" | "while" => self.branches += 1,
            "foreach" => {
                self.branches += 1;
                self.set(rest.split(char::is_whitespace).next().unwrap_or(""), None, false);
            }
            "endif" | "endwhile" | "endfor" => self.branches = self.branches.saturating_sub(1),
            "function" | "procedure" | "unquoted" | "final" => {
                self.body = !(line.contains("!return ") || line.contains(") return "));
            }
            "endfunction" | "endprocedure" => self.body = false,
            "end" if ["function", "procedure"].contains(&rest) => self.body = false,
            _ => self.assignment(&line),
        }
    }

    /// `$x = "…"`, `global $x = "…"`, `x ?= '…'`.
    fn assignment(&mut self, line: &str) {
        let line = ["global ", "local "].iter().find_map(|w| line.strip_prefix(w)).unwrap_or(line).trim_start();
        let start = usize::from(line.starts_with('$'));
        let end = line[start..].find(|c: char| !is_name(c)).map_or(line.len(), |i| i + start);
        let (name, rest) = line.split_at(end);
        let rest = rest.trim_start();
        let (perhaps, rest) = rest.strip_prefix('?').map_or((false, rest), |r| (true, r));
        let Some(value) = rest.strip_prefix('=').filter(|r| !r.starts_with('=')) else { return };
        let value = value.trim();
        let literal = ['"', '\''].iter().find_map(|q| {
            let inside = value.strip_prefix(*q)?.strip_suffix(*q)?;
            (!inside.contains([*q, '$']) && !has_call(inside)).then(|| inside.to_string())
        });
        self.set(name, literal, perhaps);
    }

    /// `add`: the name may keep the value it has.
    fn set(&mut self, name: &str, value: Option<String>, add: bool) {
        if name.is_empty() || name == "$" {
            return;
        }
        if !name.starts_with('$') {
            self.out.names.insert(name.to_string());
        }
        let add = add || self.branches > 0;
        // In a function the name may be its own, and nobody knows when the function is called.
        let value = value.filter(|_| !self.body);
        let value = match (value, self.names.remove(name)) {
            (None, _) => Value::Unknown,
            (Some(_), Some(Value::Unknown)) if add => Value::Unknown,
            (Some(value), Some(Value::Known(mut all))) if add => {
                if !all.contains(&value) {
                    all.push(value);
                }
                if all.len() > MOST_VALUES {
                    Value::Unknown
                } else {
                    Value::Known(all)
                }
            }
            (Some(value), _) => Value::Known(vec![value]),
        };
        self.names.insert(name.to_string(), value);
    }

    fn path(&mut self, path: &str) {
        let mut read = self.read;
        let paths = self.expand(path, 0, &mut read);
        self.read = read;
        let Some(paths) = paths else {
            self.out.uncertain = true;
            return;
        };
        for path in paths {
            let path = path.trim();
            if !path.is_empty() && self.seen.insert(path.to_string()) {
                self.out.paths.push(path.to_string());
            }
        }
    }

    /// With values in the places of names. `None`: it is not certain, or too much.
    fn expand(&self, text: &str, depth: usize, read: &mut usize) -> Option<Vec<String>> {
        // An empty value is work too.
        *read += text.len() + 1;
        if depth > DEEPEST || text.len() > LONGEST || *read > MOST_READ || text.contains("##") || has_call(text) {
            return None;
        }
        let mut out = vec![String::new()];
        let mut rest = text;
        while let Some(first) = rest.chars().next() {
            let sign = if first == '$' { 1 } else { 0 };
            let end = rest[sign..].find(|c: char| !is_name(c)).map_or(rest.len(), |i| i + sign);
            let token = &rest[..end.max(first.len_utf8())];
            rest = &rest[token.len()..];
            match self.names.get(token) {
                Some(Value::Unknown) => return None,
                Some(Value::Known(values)) if !(self.body && sign == 1) => {
                    let mut all = Vec::new();
                    for value in values {
                        all.extend(self.expand(value, depth + 1, read)?);
                    }
                    if out.len() * all.len() > MOST_VALUES {
                        return None;
                    }
                    match &all[..] {
                        [one] => out.iter_mut().for_each(|o| o.push_str(one)),
                        _ => out = out.iter().flat_map(|o| all.iter().map(move |v| format!("{o}{v}"))).collect(),
                    }
                }
                _ if sign == 1 => return None,
                _ => out.iter_mut().for_each(|o| o.push_str(token)),
            }
            if out.iter().any(|o| o.len() > LONGEST) {
                return None;
            }
        }
        Some(out)
    }
}

pub fn is_name(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

/// `%name(`: a function. `%20` is not.
fn has_call(text: &str) -> bool {
    text.split('%').skip(1).any(|t| {
        let end = t.find(|c: char| !is_name(c)).unwrap_or(t.len());
        end > 0 && t[end..].starts_with('(')
    })
}

/// A line without `/' … '/` in it.
fn without_comments(line: &str) -> String {
    let (mut out, mut rest) = (String::new(), line);
    while let Some((before, after)) = rest.split_once("/'").and_then(|(b, a)| Some((b, a.split_once("'/")?.1))) {
        out += before;
        rest = after;
    }
    out + rest
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::clock::{linear, thread_time};

    #[track_caller]
    fn check(text: &str, paths: &[&str], uncertain: bool) {
        let paths = paths.iter().map(|p| p.to_string()).collect();
        let got = scan(text);
        assert_eq!((got.paths, got.uncertain), (paths, uncertain), "{text}");
    }

    #[test]
    fn what_is_written() {
        check(
            "@startuml\r\n!include a.puml\r\n  !include_many b c.puml\n!includesub d.puml!PART\n!include_once e.puml!2",
            &["a.puml", "b c.puml", "d.puml", "e.puml"],
            false,
        );
        check(
            "!includeurl https://a.b/x.puml?raw=true\n!include\t<tupadr3/common>",
            &["https://a.b/x.puml?raw=true", "<tupadr3/common>"],
            false,
        );
        check(
            "!theme x from https://a.b/t\n!theme y from t/\n!theme cyborg",
            &["https://a.b/t/puml-theme-x.puml", "t/puml-theme-y.puml"],
            false,
        );
        check("!include a.puml\n!include a.puml", &["a.puml"], false);
        check("\u{feff}!include a.puml /' why '/", &["a.puml"], false);
        check("' !include a.puml\n/' !include b.puml '/\n/'\n!include c.puml\n'/\n!INCLUDE d.puml\nA -> B : !include e.puml", &[], false);
        check("!include", &[], false);
    }

    #[test]
    fn values_of_the_same_text() {
        let devicons = "https://raw.githubusercontent.com/tupadr3/plantuml-icon-font-sprites/master/devicons";
        check(
            &format!("!define DEVICONS {devicons}\n!include DEVICONS/java.puml"),
            &[&format!("{devicons}/java.puml")],
            false,
        );
        for start in
            ["!$d = \"https://a.b\"", "!$d='https://a.b'", "!global $d = \"https://a.b\"", "!$d ?= \"https://a.b\""]
        {
            check(&format!("{start}\n!include $d/x"), &["https://a.b/x"], false);
        }
        check("!D = \"https://a.b\"\n!include D/x", &["https://a.b/x"], false);
        check("!define H a.b\n!define D https://H/y\n!include D/x", &["https://a.b/y/x"], false);
        // Only whole names, and only after they are known.
        check(
            "!define D https://a.b\n!include D_/x\n!include xD/x\n!include D/%20x",
            &["D_/x", "xD/x", "https://a.b/%20x"],
            false,
        );
        check("!include D/x\n!define D https://a.b\n!undef D\n!include D/y", &["D/x", "D/y"], false);
        check("!define D https://a.b\n!define D https://c.d\n!include D/x", &["https://c.d/x"], false);
    }

    /// What a condition says may depend on another file.
    #[test]
    fn both_branches_count() {
        check(
            "!if (%load_json(\"a.json\").key == 1)\n!include https://a.b/1\n!else\n!include https://a.b/2\n!endif",
            &["https://a.b/1", "https://a.b/2"],
            false,
        );
        check("!$u = \"https://a.b/0\"\n!if $x\n!$u = \"https://a.b/1\"\n!else\n!$u = \"https://a.b/2\"\n!endif\n!include $u", &["https://a.b/0", "https://a.b/1", "https://a.b/2"], false);
        let many: String = (0..20).map(|i| format!("!$u = \"{i}\"\n")).collect();
        check(&format!("!ifdef X\n{many}!endif\n!include $u"), &[], true);
    }

    #[test]
    fn what_is_not_certain() {
        for text in [
            "!include $nobody/x",
            "!$u = \"https://a.b/\" + $key\n!include $u",
            "!$u = \"https://a.b/$key\"\n!include $u",
            "!$u = %string(\"x\")\n!include $u",
            "!include %string(\"x\")",
            "!define U(x) https://a.b/x\n!include U(1)",
            "!define U U\n!include U",
            "!define A x\n!include A##b",
            "!foreach $x in [\"a\", \"b\"]\n!include $x\n!endfor",
            "!$x = \"a\"\n!procedure $p($x)\n!include $x\n!endprocedure\n$p(\"b\")",
            "!function $f()\n!global $x = \"a\"\n!endfunction\n!include $x",
        ] {
            check(text, &[], true);
        }
        check("!function $f() return \"x\"\n!$x = \"a\"\n!include $x", &["a"], false);
        check("!procedure $p()\n!include a\n!endprocedure\n!$x = \"b\"\n!include $x", &["a", "b"], false);
    }

    /// A short text must not become a long one, or long work.
    #[test]
    fn there_is_a_limit() {
        let nested = |last: &str, count: usize| {
            let levels: String =
                (1..=DEEPEST).map(|i| format!("!define N{i} {}\n", format!("N{} ", i - 1).repeat(count))).collect();
            format!("!define N0 {last}\n{levels}")
        };
        let start = thread_time();
        for (last, count) in [("x", 7), ("x", 30), ("", 30), ("", 1000)] {
            let text = nested(last, count);
            check(&format!("{text}!include N{}", DEEPEST - 1), &[], true);
            check(&format!("{text}{}", format!("!include N{}\n", DEEPEST - 1).repeat(10_000)), &[], true);
        }
        let slashes = "/".repeat(1 << 20);
        check(&format!("!include {slashes}"), &[], true);
        check(&format!("!define S {slashes}\n{}", "!include S\n".repeat(10_000)), &[], true);
        let longest = "/".repeat(LONGEST);
        check(&format!("!include {longest}"), &[&longest], false);
        check(&format!("!include {longest}x"), &[], true);
        // As many as a large library has.
        let many: String = (0..2000).map(|i| format!("!include D/{i}.puml\n")).collect();
        let got = scan(&format!("!define D https://a.b/{}\n{many}", "x".repeat(80)));
        assert_eq!((got.paths.len(), got.uncertain), (2000, false));
        // Under a second without optimization on a fast machine; the rest is for a slow one.
        let took = thread_time() - start;
        assert!(took < std::time::Duration::from_secs(5), "{took:?}");
    }

    /// The limit above does not see work that grows as the square but is still short enough for these texts.
    #[test]
    fn the_time_grows_with_the_text() {
        let work = |text: &String| _ = std::hint::black_box(scan(text));
        linear("different paths", 5000, |n| (0..n).map(|i| format!("!include {i}\n")).collect(), work);
        linear("one path many times", 5000, |n| "!include a\n".repeat(n), work);
        linear("names", 2000, |n| (0..n).map(|i| format!("!$v{i} = \"a\"\n")).collect(), work);
        linear("comments in a line", 20_000, |n| format!("!include {}", "/''/".repeat(n)), work);
        linear("a long line", 1 << 18, |n| format!("!include {}", "/".repeat(n)), work);
    }

    #[track_caller]
    fn check_links(language: Language, text: &str, yes: &[&str], no: &[&str]) {
        let got = links(text, language);
        let has = |l: &&&str| got.contains(**l);
        assert!(yes.iter().all(|l| has(&l)) && !no.iter().any(|l| has(&l)), "{text}: {got:?}");
    }

    #[test]
    fn links_of_a_text() {
        use Language::*;
        check_links(
            PlantUml,
            "class A [[https://a.b/x?y=1&z=2#c{tip} name]]\nA : [[[docs/x.md label]]]\nclass B [[\"https://a.b/c d\"]]\n\
             url of A is [[https://a.b:8080/]]\nContainer(w, \"W\", $link=\"https://a.b/?a=1\")",
            &["https://a.b/x?y=1&z=2#c", "docs/x.md", "https://a.b/c d", "https://a.b:8080/", "https://a.b/?a=1"],
            &["https://a.b/x", "https://a.b/c", "https://a.b/"],
        );
        check_links(
            PlantUml,
            "!define HOST https://a.b\n!$x = \"https://c.d\"\nclass A [[HOST/x]]\nclass B [[$x/y]]\n\
             Person(p, \"P\", $link=$x)\nPerson(q, \"Q\", $x)",
            &["https://a.b/x", "https://c.d/y", "https://c.d"],
            &["HOST/x", "$x/y"],
        );
        // What another file or an answer may have a part in.
        check_links(
            PlantUml,
            "!$j = %load_json(\"a.json\")\n!$u = \"https://a.b/\" + $j.x\n!include b.puml\n\
             class A [[$u]]\nclass B [[$other/x]]\nclass C [[https://a.b/$j]]\n' [[https://no.t/1]]\n\
             /' [[https://no.t/2]]\n[[https://no.t/3]] '/",
            &["https://a.b/"],
            &["$u", "$other/x", "https://a.b/$j", "https://no.t/1", "https://no.t/2", "https://no.t/3"],
        );
        // Each diagram has values of its own.
        check_links(
            PlantUml,
            "@startuml\n!define H https://a.b\n@enduml\n@startuml\nclass A [[H/x]]\n@enduml",
            &["H/x"],
            &["https://a.b/x"],
        );
        check_links(
            Mermaid,
            "flowchart TD\nclick A \"https://a.b/c d\" \"tip\"\nclick B href \"docs/x.md\"\nclick C https://a.b/?x=1\n\
             %% https://no.t",
            &["https://a.b/c d", "docs/x.md", "https://a.b/?x=1"],
            &["https://a.b/", "https://no.t"],
        );
    }

    #[test]
    fn links_take_little_time() {
        let find = |text: &String| _ = std::hint::black_box(links(text, Language::PlantUml));
        linear("links", 2000, |n| (0..n).map(|i| format!("class A{i} [[https://a.b/{i}]]\n")).collect(), find);
        linear("quotes", 20_000, |n| "\"[[(".repeat(n), find);
        let start = thread_time();
        let values: String = (0..16).map(|i| format!("!$v ?= \"{}{i}\"\n", "x".repeat(1000))).collect();
        find(&format!("{values}{}", "class A [[$v]]\n".repeat(10_000)));
        let took = thread_time() - start;
        assert!(took < std::time::Duration::from_secs(5), "{took:?}");
    }

    #[test]
    fn words_with_a_value() {
        let names =
            scan("!define KEY x\n!define EMPTY\n!define F(x) y\n!$v = \"a\"\n!W = %f()\n!definelong L\n!enddefinelong")
                .names;
        assert_eq!(names, ["KEY", "EMPTY", "W", "L"].map(String::from).into());
        let has_name = |path| words(path).any(|w| names.contains(w));
        assert!(has_name("https://a.b/x-KEY.puml") && has_name("KEY"));
        assert!(!has_name("https://a.b/xKEY/KEY_/key/F"));
    }

    #[test]
    fn all_diagrams_of_a_text() {
        fn all(text: &str) -> Vec<&str> {
            diagrams(text).collect()
        }
        let (one, two) = ("x\n@startuml\n!include a\n@enduml\n", "@startuml\n!include b\n@enduml");
        assert_eq!(all(&format!("{one}!include between\n{two}\n!include after")), [one, &format!("{two}\n")]);
        assert_eq!(all("!include a\n!include b"), ["!include a\n!include b"]);
        assert_eq!(all("  @StartUml\r\nя\r\n@endUML"), ["  @StartUml\r\nя\r\n@endUML"]);
        assert_eq!(all("@startuml\na\n@enduml\n@startuml\nb"), ["@startuml\na\n@enduml\n", "@startuml\nb"]);
        assert_eq!(all(&"@startuml\n@enduml\n".repeat(50)).len(), MOST_DIAGRAMS);
        assert!(includes("!include a") && includes("!theme a from b") && !includes("!theme a\n!define x"));
    }

    /// The engine forgets values after `@enduml`.
    #[test]
    fn a_value_is_for_its_own_diagram() {
        let its = scan_all(
            "@startuml\n!define X a\n!include X\n@enduml\n@startuml\n!include X\n!include X/c\n!include a\n@enduml",
        );
        assert_eq!(its.paths, ["a", "X", "X/c"]);
        assert!(!its.uncertain && its.names.contains("X"));
        assert!(scan_all("@startuml\n@enduml\n@startuml\n!include %f()\n@enduml").uncertain);
    }
}
