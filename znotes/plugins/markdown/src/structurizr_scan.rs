//! What a text of Structurizr includes and extends, and which themes and icons it names, read without the program that
//! draws.
//!
//! As in include_scan.rs, an address is offered to the user only if it is written in one text. So a value counts only if
//! it is given in the same text above the address, and is made of such values. `!var` does not count after `!include`:
//! that file may have given it another value. After `workspace extends` no value above it counts: the program forgets them
//! and takes those of the file. The environment of znotes is never looked at.
//!
//! The address of a link is offered only as it stands in the text, without any values.

use crate::include_scan::Scan;
use crate::structurizr_lines::{is_json_name, lines, words, Result, Values, EXTENDS_WORD, LONGEST_PATH};
use crate::structurizr_text::is_remark;
use std::collections::HashSet;

/// Is there anything to look for: a file, a theme or an icon?
pub fn includes(text: &str) -> bool {
    // `Reader::statement` says more exactly what they are.
    const WORDS: [&str; 3] = ["!include", "theme", "icon"];
    let is = |at: usize| WORDS.iter().any(|w| text.get(at..at + w.len()).is_some_and(|t| t.eq_ignore_ascii_case(w)));
    text.contains(EXTENDS_WORD) || text.match_indices(['!', 't', 'T', 'i', 'I']).any(|(at, _)| is(at))
}

/// Themes and icons as the text names them, each one once.
#[derive(Debug, Default, PartialEq)]
pub struct Looks {
    pub themes: Vec<String>,
    pub icons: Vec<String>,
}

/// An address with the whole icon in it.
pub fn is_data(name: &str) -> bool {
    name.starts_with("data:image/")
}

/// What does not matter up to its end.
enum Inside {
    Remark,
    /// Code in another language.
    Code,
}

#[derive(Default)]
struct Reader {
    values: Values,
    seen: HashSet<String>,
    out: Scan,
    looks: Looks,
    of_looks: HashSet<(bool, String)>,
    /// Blocks that are open, by their first words. A file that is included may close one or open another: then a look may
    /// not be found, and it is not there in the picture either.
    blocks: Vec<Block>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
enum Block {
    /// `views` and `styles`: a theme may stand there.
    Views,
    /// `element` in `styles`, or what looks so.
    Element,
    Other,
}

/// Of one text, up to the first line that cannot be right: the program does not go further either.
pub fn scan(text: &str) -> Scan {
    read(text).out
}

/// The same for looks. What is put together from another file is not there: the program says so to the user.
pub fn looks(text: &str) -> Looks {
    read(text).looks
}

fn read(text: &str) -> Reader {
    let mut reader = Reader::default();
    statements(text, |first, words| {
        let is_right = reader.statement(first, words).is_ok();
        reader.out.uncertain |= !is_right;
        is_right
    });
    reader
}

/// Every address after `url` that stands in the text itself, whole.
pub fn links(text: &str) -> HashSet<String> {
    let mut out = HashSet::new();
    statements(text, |first, words| {
        if let ("url", [_, url]) = (first, words) {
            // The name of a value is not a part of an address, and Structurizr has its own addresses of other views and
            // workspaces: `{workspace}/…`.
            if !url.contains("${") && !url.starts_with('{') {
                out.insert(url.clone());
            }
        }
        true
    });
    out
}

/// Lines that say something, with the first word in small letters, as long as `each` wants more.
fn statements(text: &str, mut each: impl FnMut(&str, &[String]) -> bool) {
    let mut inside = None;
    for line in lines(text).unwrap_or_default() {
        let text = line.text.trim();
        if text.is_empty() && line.block.is_none() || is_remark(text) {
            continue;
        }
        match inside {
            Some(Inside::Code) if text == "}" => inside = None,
            Some(Inside::Remark) if text.ends_with("*/") => inside = None,
            Some(_) => {}
            None if text.starts_with("/*") => inside = (!text.ends_with("*/")).then_some(Inside::Remark),
            None => {
                let mut words = words(text);
                words.extend(line.block);
                let opens = words.last().is_some_and(|w| w == "{");
                if words.len() >= 3 && words[1] == "=" {
                    words.drain(..2);
                }
                let first = words[0].to_ascii_lowercase();
                if opens && (first == "!script" || first == "!plugin") {
                    inside = Some(Inside::Code);
                } else if !each(&first, &words) {
                    break;
                }
            }
        }
    }
}

impl Reader {
    fn statement(&mut self, first: &str, words: &[String]) -> Result<()> {
        let place = self.blocks.last().copied();
        if first == "}" {
            self.blocks.pop();
        } else if words.last().is_some_and(|w| w == "{") {
            self.blocks.push(match first {
                "views" | "styles" | "light" | "dark" => Block::Views,
                "element" => Block::Element,
                _ => Block::Other,
            });
        }
        // The text may be a file that is included in such a block.
        let is_in = |block: Block| place.is_none_or(|p| p == block);
        match (first, words) {
            ("theme" | "themes", [_, names @ ..]) if is_in(Block::Views) => {
                names.iter().try_for_each(|name| self.look(true, name))?;
            }
            ("icon", [_, name]) if is_in(Block::Element) => self.look(false, name)?,
            ("!const" | "!var", [_, name, value]) => match (self.known(name)?, self.known(value)?) {
                (Some(name), Some(value)) => self.values.set(&name, value, first == "!var")?,
                (Some(name), None) => self.values.forget(&name),
                // It may be any of them.
                (None, _) => self.values.clear(),
            },
            ("!include", [_, path]) => {
                if let Some(path) = self.path(path)? {
                    self.add(path);
                }
                self.values.forget_vars();
            }
            ("workspace", [_, word, rest @ ..]) => {
                let word = self.known(word)?;
                // If nobody knows the word, it may be this one.
                if word.as_ref().is_some_and(|w| w != EXTENDS_WORD) {
                    return Ok(());
                }
                self.out.uncertain |= word.is_none();
                if let (Some(_), [path, brace]) = (word, rest) {
                    if let Some(path) = self.path(path)?.filter(|p| brace == "{" && !is_json_name(p)) {
                        self.out.bases.insert(path.clone());
                        self.add(path);
                    }
                }
                self.values.clear();
            }
            _ => {}
        }
        Ok(())
    }

    fn look(&mut self, is_theme: bool, word: &str) -> Result<()> {
        // Only an icon may be in the text itself.
        let fits = |name: &String| name.len() <= LONGEST_PATH || !is_theme && is_data(name);
        if let Some(name) = self.known(word)?.filter(fits) {
            if self.of_looks.insert((is_theme, name.clone())) {
                if is_theme { &mut self.looks.themes } else { &mut self.looks.icons }.push(name);
            }
        }
        Ok(())
    }

    /// `None`: only the program can put it together.
    fn path(&mut self, word: &str) -> Result<Option<String>> {
        let path = self.known(word)?.filter(|p| p.len() <= LONGEST_PATH);
        self.out.uncertain |= path.is_none();
        Ok(path)
    }

    fn add(&mut self, path: String) {
        if self.seen.insert(path.clone()) {
            self.out.paths.push(path);
        }
    }

    /// With values in the places of names. `None`: one of them is not known here.
    fn known(&mut self, word: &str) -> Result<Option<String>> {
        if self.values.has_all(word) {
            self.values.put(word.into()).map(Some)
        } else {
            Ok(None)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::clock::{linear, thread_time};

    #[track_caller]
    fn check(text: &str, paths: &[&str], uncertain: bool) {
        let got = scan(text);
        assert_eq!((got.paths, got.uncertain), (paths.iter().map(|p| p.to_string()).collect(), uncertain), "{text}");
    }

    #[test]
    fn what_is_written() {
        check(
            "\u{feff}!include a.dsl\r\n  !INCLUDE \"b c.dsl\"\n!include https://a.b/x.dsl?raw=true\nx = !include d\n!inc\\\nlude e",
            &["a.dsl", "b c.dsl", "https://a.b/x.dsl?raw=true", "d", "e"],
            false,
        );
        check("!include a\n!include a", &["a"], false);
        // In any block, but not in remarks and in code.
        check("model {\nproperties {\n!include a\n}\n}", &["a"], false);
        check("// !include a\n# !include a\n/* !include a */\n/*\n!include a\n*/\n!include b", &["b"], false);
        check("!script groovy {\n!include a\n}\n!include b", &["b"], false);
        check("a -> b \"!include c\"\n!include\n!include a b\nperson \"\"\"\n!include d\n\"\"\"", &[], false);
        assert!(includes("x\n !Include a") && !includes("!inclu") && !includes("include a !я!includ"));
    }

    #[test]
    fn values_of_the_same_text() {
        check("!const H https://a.b\n!var P x\n!include ${H}/${P}.dsl", &["https://a.b/x.dsl"], false);
        check("!const H a.b\n!const U \"https://${H}\"\n!include ${U}/x", &["https://a.b/x"], false);
        check("!var P x\n!var P y\n!include ${P}", &["y"], false);
        check("!include a\n!var P y\n!include ${P}", &["a", "y"], false);
        check("!const H x\n!include a\n!include ${H}", &["a", "x"], false);
        // Not a name.
        check("!include ${}\n!include ${a b}/${", &["${}"], false);
    }

    /// Each of these might bring the text of another file into an address.
    #[test]
    fn what_is_not_certain() {
        for text in [
            "!include https://a.b/${KEY}",
            "!include https://a.b/${HOME}",
            "!const A \"${KEY}\"\n!include https://a.b/${A}",
            "!const A \"${KEY}\"\n!const B \"x${A}\"\n!include https://a.b/${B}",
            "!const A x\n!var B \"${KEY}\"\n!include ${A}/${B}",
            "!var A x\n!var A \"${KEY}\"\n!include https://a.b/${A}",
            "!include https://a.b/${A}\n!const A x",
            "workspace extends ${KEY} {\n!include https://a.b/${A}",
            "!var A x\n!var ${KEY} y\n!include https://a.b/${A}",
        ] {
            check(text, &[], true);
        }
        check("!const A x\nworkspace extends base.dsl {\n!include https://a.b/${A}", &["base.dsl"], true);
        check("!var A x\nworkspace extends base.dsl {\n!include https://a.b/${A}", &["base.dsl"], true);
        check("!var A x\n!include a\n!include https://a.b/${A}", &["a"], true);
        check("!var A x\n!include ${KEY}\n!const B ${A}\n!include https://a.b/${B}", &[], true);
        // The program stops there.
        check("!include a\n!const A x\n!const A y\n!include b", &["a"], true);
    }

    #[test]
    fn what_a_workspace_extends() {
        let bases = |text: &str| -> Vec<String> {
            let mut all: Vec<_> = scan(text).bases.into_iter().collect();
            all.sort();
            all
        };
        for (text, path) in [
            ("workspace extends a.dsl {\n}", "a.dsl"),
            ("// b\nWorkspace \"extends\" \"a b.dsl\" {", "a b.dsl"),
            ("workspace extends https://a.b/x.dsl {", "https://a.b/x.dsl"),
            ("!const H https://a.b\n!var P x\nworkspace extends ${H}/${P} {", "https://a.b/x"),
            ("!const E extends\nworkspace ${E} a.dsl {", "a.dsl"),
        ] {
            check(text, &[path], false);
            assert_eq!(bases(text), [path], "{text}");
        }
        // The program stops there, or does not read such a file.
        for text in [
            "workspace extends a.dsl",
            "workspace extends {",
            "workspace extends a.dsl b.dsl {",
            "workspace Extends a.dsl {",
            "workspace \"Name\" extends {",
            "workspace extends https://a.b/x.json {",
            "workspace extends x.JSON {",
            "person extends https://a.b/x {",
        ] {
            check(text, &[], false);
        }
        check("workspace extends a {\n!include b\n}", &["a", "b"], false);
        assert_eq!(bases("workspace extends a {\n!include b\n}"), ["a"]);
        // What stands above it is not known any more, and the file may have given all of them other values.
        for above in ["!const A x", "!var A x"] {
            check(&format!("{above}\nworkspace extends a {{\n!include https://a.b/${{A}}"), &["a"], true);
        }
        check("workspace extends a {\n!const A x\n!include https://a.b/${A}", &["a", "https://a.b/x"], false);
        // It may be `extends`.
        check("!const A x\nworkspace ${W} a {\n!include https://a.b/${A}", &[], true);
        check("!const A x\n!const N y\nworkspace ${N} a {\n!include https://a.b/${A}", &["https://a.b/x"], false);
        assert!(includes("workspace extends a {") && !includes("workspace a {"));
    }

    #[test]
    fn links_of_a_text() {
        let text = "!const H https://a.b\nurl https://a.b/x?y=1#z\n URL \"docs/a b.md\"\nurl ${H}/x\nurl {workspace}/diagrams#a\n\
                    // url https://no.t/1\n/*\nurl https://no.t/2\n*/\n!script groovy {\nurl https://no.t/3\n}\n\
                    url https://no.t/4 x\nperson https://no.t/5\nurl https://c.\\\n  d/e";
        let want = ["https://a.b/x?y=1#z", "docs/a b.md", "https://c.d/e"];
        assert_eq!(links(text), want.map(String::from).into());
        linear(
            "links",
            5000,
            |n| (0..n).map(|i| format!("url https://a.b/{i}\n")).collect(),
            |t: &String| _ = std::hint::black_box(links(t)),
        );
    }

    #[test]
    fn there_is_a_limit() {
        let start = thread_time();
        let double: String = (1..40).map(|i| format!("!const A{i} \"${{A{}}}${{A{}}}\"\n", i - 1, i - 1)).collect();
        check(&format!("!const A0 xxxx\n{double}!include ${{A39}}"), &[], true);
        let long = "x".repeat(60_000);
        check(&format!("!const A {long}\n{}", "!include ${A}\n".repeat(10_000)), &[], true);
        let longest = "/".repeat(LONGEST_PATH);
        check(&format!("!include {longest}"), &[&longest], false);
        check(&format!("!include {longest}x"), &[], true);
        let took = thread_time() - start;
        assert!(took < std::time::Duration::from_secs(5), "{took:?}");
    }

    #[test]
    fn the_time_grows_with_the_text() {
        let work = |text: &String| _ = std::hint::black_box((includes(text), scan(text)));
        linear("different paths", 5000, |n| (0..n).map(|i| format!("!include {i}\n")).collect(), work);
        linear("values and paths", 5000, |n| (0..n).map(|i| format!("!var V{i} a\n!include a\n")).collect(), work);
        let first = |n| (0..n).map(|i| format!("!var V{i} a\n")).collect::<String>() + &"!include a\n".repeat(n);
        linear("values, then paths", 5000, first, work);
        let bases = |n| (0..n).map(|i| format!("!const V{i} a\nworkspace extends ${{V{i}}} {{\n")).collect();
        linear("values and bases", 5000, bases, work);
        linear("a value again and again", 5000, |n| "!var V a\n!var V ${X}\n".repeat(n), work);
        for (about, part) in [
            ("signs", "${"),
            ("names", "${a"),
            ("quotes", "\"!"),
            ("lines that go on", "!include \\\n"),
            ("blocks", "a \"\"\"\n"),
            ("remarks", "/*\n"),
            ("words", "{ "),
        ] {
            linear(about, 20_000, |n| format!("!include {}", part.repeat(n)), work);
        }
    }

    #[test]
    fn themes_and_icons() {
        #[track_caller]
        fn check(text: &str, themes: &[&str], icons: &[&str]) {
            let want = |all: &[&str]| all.iter().map(|a| a.to_string()).collect::<Vec<_>>();
            assert_eq!(looks(text), Looks { themes: want(themes), icons: want(icons) }, "{text}");
        }
        let text =
            "!const H https://a.b\nworkspace {\nviews {\nTheme default\nthemes ${H}/a.json \"b c.json\" default\n\
                    styles {\ntheme ${H}/c.json\nelement A {\nicon ${H}/a.png\nIcon b.svg\nicon b.svg\n}\nlight {\n\
                    element B {\nicon data:image/png;base64,AA==\n}\n}\n}\n}\n}";
        let themes = ["default", "https://a.b/a.json", "b c.json", "https://a.b/c.json"];
        check(text, &themes, &["https://a.b/a.png", "b.svg", "data:image/png;base64,AA=="]);
        // A file that is included may start anywhere.
        check("theme a\nicon b\nelement X {\nicon c\n}\ntheme d", &["a", "d"], &["b", "c"]);
        // Here they are other words.
        let other = "views {\nproperties {\ntheme a\nicon b\n}\nicon c\nelement A {\ntheme d\n}\nbranding {\nicon e\n}\n}\n// theme f";
        check(other, &[], &[]);
        // The values of other texts.
        check("theme https://a.b/${KEY}\nicon ${KEY}\ntheme x", &["x"], &[]);
        check("!var A x\ntheme ${A}\n!include f\ntheme https://a.b/${A}\nicon ${A}", &["x"], &[]);
        check("!const A \"${KEY}\"\ntheme https://a.b/${A}", &[], &[]);
        // What stands above `workspace extends` is not known after it, and the file may have given it another value.
        for above in ["!const A x", "!var A x", "!const A x\n!const W extends"] {
            let word = if above.ends_with("extends") { "${W}" } else { "extends" };
            let text = format!("{above}\nworkspace {word} a {{\nviews {{\ntheme https://a.b/${{A}}\ntheme b\nelement C {{\nicon ${{A}}");
            check(&text, &["b"], &[]);
        }
        check("!const A x\nworkspace ${W} a {\nviews {\ntheme ${A}\ntheme b", &["b"], &[]);
        check("workspace extends a {\n!const A x\nviews {\ntheme https://a.b/${A}", &["https://a.b/x"], &[]);
        let long = "x".repeat(LONGEST_PATH + 1);
        check(&format!("theme {long}\nicon {long}"), &[], &[]);
        let data = format!("data:image/png;base64,{long}");
        check(&format!("theme {data}\nicon {data}"), &[], &[&data]);
        for (text, want) in [("x\n THEMES a", true), ("Icon b", true), ("title the item", false)] {
            assert_eq!(includes(text), want, "{text}");
        }
        linear(
            "looks",
            5000,
            |n| (0..n).map(|i| format!("theme {i}\nelement A {{\nicon {i}\n}}\n")).collect(),
            |t: &String| _ = std::hint::black_box(looks(t)),
        );
    }

    /// It works in znotes itself: no bytes may stop it.
    #[test]
    fn any_bytes() {
        let parts = [
            "!include ",
            "!const ",
            "!var ",
            "A ",
            "${A}",
            "${",
            "}",
            "{",
            "\"",
            "\"\"\"",
            "\\",
            "\n",
            "\r",
            " = ",
            "/*",
            "*/",
            "//",
            "#",
            "!script x {",
            "extends ",
            "theme ",
            "icon ",
            "element {",
            "workspace ",
            "workspace extends x {\n",
            "я",
            "\u{feff}",
            "\0",
            "\u{2028}",
            "https://a.b/",
        ];
        let mut seed = 1u64;
        let mut next = |most: usize| {
            seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
            (seed >> 33) as usize % most
        };
        for n in 0..20_000 {
            let mut bytes = Vec::new();
            for _ in 0..next(40) {
                match next(4) {
                    0 => bytes.push(next(256) as u8),
                    _ => bytes.extend(parts[next(parts.len())].bytes()),
                }
            }
            let text = String::from_utf8_lossy(&bytes);
            let got = scan(&text);
            assert!(looks(&text).themes.iter().all(|t| t.len() <= LONGEST_PATH), "{n}: {text}");
            assert!(got.paths.iter().all(|p| p.len() <= LONGEST_PATH), "{n}: {text}");
        }
    }
}
