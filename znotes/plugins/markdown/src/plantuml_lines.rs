//! Lines of a text of PlantUML that parts of its picture are from.
//!
//! The engine writes a line only for some kinds of diagrams, and for what a procedure or a library draws it is the line
//! there, not the one of the user. So names of elements and words in the picture are looked for in the text too. What
//! may be from several lines has none: a wrong line is worse than the first one.

use crate::include_scan::{diagrams, is_name, MOST_DIAGRAMS};
use roxmltree::Node;
use std::cell::Cell;
use std::collections::{HashMap, HashSet};

/// Lines looked at for one name.
const MOST_LINES: usize = 200;
/// So many bytes of lines are read for one diagram. After that nothing is found: a text may be one long line.
const MOST_READ: usize = 64 << 20;
/// Macros of C4 that name an element but do not draw one.
const NOT_ELEMENTS: [&str; 9] = ["Rel", "BiRel", "Lay_", "Layout", "Update", "Add", "Increment", "SetIndex", "SHOW"];

pub struct Lines<'a> {
    parts: Vec<Part>,
    /// Elements by the diagram and the name that the engine gives them.
    names: HashMap<(usize, &'a str), &'a str>,
    /// Which of the arrows between the same two one is.
    turns: HashMap<(usize, &'a str), usize>,
    /// The picture has several diagrams, each in an `<svg>` of its own.
    sheet: Option<roxmltree::NodeId>,
}

/// One diagram of a block.
#[derive(Default)]
struct Part {
    /// The number of its first line, from 1.
    first: u32,
    lines: Vec<String>,
    /// Numbers of the engine are those of this text.
    is_plain: bool,
    is_gantt: bool,
    /// In a procedure, or not a line of the diagram at all.
    aside: HashSet<u32>,
    words: HashMap<String, Vec<u32>>,
    /// Calls that draw an element, and those that draw an arrow.
    elements: HashMap<String, u32>,
    arrows: HashMap<(String, String), Vec<u32>>,
    calls: HashSet<u32>,
    /// Of `MOST_READ`.
    read: Cell<usize>,
}

/// Lines of a text, whatever they end with.
pub fn split(text: &str) -> impl Iterator<Item = &str> {
    text.split('\n').flat_map(|l| l.strip_suffix('\r').unwrap_or(l).split('\r'))
}

/// Without what tells diagrams of one picture from each other.
fn own(id: &str) -> &str {
    let rest = id.strip_prefix('d').map(|r| r.trim_start_matches(|c: char| c.is_ascii_digit()));
    rest.and_then(|r| r.strip_prefix('-')).unwrap_or(id)
}

/// Of a call: `Person(u, "User")`, `$box(A)`. The name, and what is in brackets.
fn call(line: &str) -> Option<(&str, Vec<&str>)> {
    let line = line.trim();
    let sign = usize::from(line.starts_with('$'));
    let end = sign + line[sign..].find(|c| !is_name(c))?;
    let inside = line[end..].trim_start().strip_prefix('(')?;
    let (mut out, mut start, mut depth, mut quoted) = (Vec::new(), 0, 0, false);
    for (i, c) in inside.char_indices() {
        match c {
            '"' => quoted = !quoted,
            _ if quoted => {}
            '(' => depth += 1,
            ')' if depth == 0 => {
                out.push(inside[start..i].trim());
                return (end > sign).then_some((&line[..end], out));
            }
            ')' => depth -= 1,
            ',' if depth == 0 => {
                out.push(inside[start..i].trim());
                start = i + 1;
            }
            _ => {}
        }
    }
    None
}

impl Part {
    fn new(text: &str, first: u32) -> Part {
        let mut part = Part { first, is_plain: true, ..Part::default() };
        let (mut body, mut comment) = (false, false);
        for (line, number) in split(text).zip(first..) {
            let line = line.trim();
            let word = line.split(|c: char| c.is_whitespace() || c == '(').next().unwrap_or("");
            let starts = matches!(word, "!procedure" | "!function" | "!unquoted" | "!final" | "!definelong");
            let is_remark = comment || line.starts_with('\'') || line.starts_with("/'");
            if comment || line.starts_with("/'") {
                comment = !line.contains("'/");
            }
            if !is_remark {
                part.is_plain &= !starts && !word.starts_with("!include") && word != "!import";
                part.is_gantt |= word == "@startgantt";
                body |= starts && !line.contains(" return ") && !line.contains("!return");
            }
            // A new line inside of a line is not a letter of the next word.
            let line = ["\\n", "\\l", "\\r", "\\t"].iter().fold(line.to_string(), |l, s| l.replace(s, "  "));
            if is_remark || body || word.starts_with(['!', '@']) {
                part.aside.insert(number);
            } else {
                part.read(&line, number);
            }
            if matches!(word, "!endprocedure" | "!endfunction" | "!enddefinelong" | "!end") {
                body = false;
            }
            part.lines.push(line);
        }
        part
    }

    fn read(&mut self, line: &str, number: u32) {
        for word in line.split(|c| !is_name(c)).filter(|w| !w.is_empty()) {
            let lines = self.words.entry(word.to_string()).or_default();
            if lines.last() != Some(&number) {
                lines.push(number);
            }
        }
        let Some((name, values)) = call(line) else { return };
        self.calls.insert(number);
        let plain = |v: &str| v.trim_matches('"').to_string();
        // `$alias = "web"` may stand anywhere.
        let named = |name: &str| {
            let its = values.iter().find_map(|v| v.strip_prefix(name)?.trim_start().strip_prefix('='));
            its.map(|v| plain(v.trim()))
        };
        let at = |i: usize| values.get(i).filter(|v| !v.starts_with('$') || !v.contains('=')).map(|v| plain(v));
        if !NOT_ELEMENTS.iter().any(|n| name.starts_with(n)) {
            if let Some(alias) = named("$alias").or_else(|| at(0)) {
                self.elements.entry(alias).or_insert(number);
            }
        }
        // The first one may be a number: `RelIndex(1, a, b)`.
        let pairs = [(named("$from").or_else(|| at(0)), named("$to").or_else(|| at(1))), (at(1), at(2))];
        for (a, b) in pairs.into_iter().filter_map(|p| p.0.zip(p.1)) {
            self.arrows.entry(sorted(a, b)).or_default().push(number);
        }
    }

    fn mentions(&self, line: &str, text: &str) -> bool {
        self.read.set(self.read.get().saturating_add(line.len()));
        self.read.get() <= MOST_READ && mentions(line, text)
    }

    fn line(&self, number: u32) -> Option<&str> {
        self.lines.get(number.checked_sub(self.first)? as usize).map(String::as_str)
    }

    /// Lines of the diagram with this text in them, as whole words.
    fn with<'s>(&'s self, text: &'s str) -> impl Iterator<Item = u32> + 's {
        let words = text.split(|c| !is_name(c)).filter(|w| !w.is_empty());
        let least = words.map(|w| self.words.get(w).map_or(&[][..], |l| l)).min_by_key(|l| l.len());
        let least = least.unwrap_or(&[]).iter().copied().take(MOST_LINES);
        least.filter(move |n| self.line(*n).is_some_and(|l| self.mentions(l, text)))
    }

    /// Where the element with one of these names, or the arrow between these two, is from.
    fn find(&self, told: Option<u32>, names: &[&str], ends: Option<(&str, &str)>, turn: usize) -> Option<u32> {
        let told = told.filter(|t| self.line(*t).is_some());
        if self.is_plain {
            return told;
        }
        let told = told.filter(|t| {
            let line = self.line(*t).unwrap_or("");
            let is_about = match ends {
                Some((a, b)) => self.mentions(line, a) && self.mentions(line, b),
                None => names.iter().any(|n| self.mentions(line, n)),
            };
            is_about && !self.aside.contains(t)
        });
        if let Some(told) = told.filter(|t| !self.calls.contains(t)) {
            return Some(told);
        }
        match ends {
            Some((a, b)) => {
                let calls = self.arrows.get(&sorted(a.to_string(), b.to_string()));
                let both = || self.with(a).find(|n| self.line(*n).is_some_and(|l| self.mentions(l, b)));
                calls.and_then(|c| c.get(turn).copied()).or(told).or_else(both)
            }
            None => {
                let call = names.iter().find_map(|n| self.elements.get(*n).copied());
                call.or(told).or_else(|| names.iter().find_map(|n| self.with(n).next()))
            }
        }
    }
}

fn sorted(a: String, b: String) -> (String, String) {
    if a <= b {
        (a, b)
    } else {
        (b, a)
    }
}

fn mentions(line: &str, text: &str) -> bool {
    let is_edge =
        |inside: Option<char>, outside: Option<char>| !(inside.is_some_and(is_name) && outside.is_some_and(is_name));
    !text.is_empty()
        && line.match_indices(text).any(|(i, _)| {
            let (before, after) = (&line[..i], &line[i + text.len()..]);
            is_edge(text.chars().next(), before.chars().next_back())
                && is_edge(text.chars().last(), after.chars().next())
        })
}

impl<'a> Lines<'a> {
    pub fn new<'i: 'a>(root: Node<'a, 'i>, text: &str) -> Lines<'a> {
        let mut first = 1;
        let mut parts = Vec::new();
        let mut from = 0;
        for its in diagrams(text) {
            // They are parts of the same text, one after another.
            let start = its.as_ptr() as usize - text.as_ptr() as usize;
            first += split(&text[from..start]).count() as u32 - 1;
            parts.push(Part::new(its, first));
            from = start;
        }
        let mut inside = root.children().filter(Node::is_element);
        let count = inside.clone().take(MOST_DIAGRAMS + 1).count();
        let is_sheet = (1..=MOST_DIAGRAMS).contains(&count) && inside.all(|n| n.tag_name().name() == "svg");
        let mut lines =
            Lines { parts, names: HashMap::new(), turns: HashMap::new(), sheet: is_sheet.then(|| root.id()) };
        let (mut part, mut arrows) = (0, Vec::new());
        for node in root.descendants().filter(Node::is_element) {
            part = lines.part(node).unwrap_or(part);
            let id = node.attribute("id").map(own);
            if let Some(name) = node.attribute("data-qualified-name") {
                for id in [id, node.attribute("data-entity-uid")].into_iter().flatten() {
                    lines.names.insert((part, id), name);
                }
            }
            if let Some(((a, b), id)) = ends(node).zip(id) {
                let number = id.trim_start_matches(|c: char| !c.is_ascii_digit()).parse().unwrap_or(0u32);
                arrows.push((part, if a <= b { (a, b) } else { (b, a) }, number, id));
            }
        }
        arrows.sort_unstable();
        arrows.dedup();
        let mut last = None;
        let mut turn = 0;
        for (part, ends, _, id) in arrows {
            turn = if last == Some((part, ends)) { turn + 1 } else { 0 };
            last = Some((part, ends));
            lines.turns.insert((part, id), turn);
        }
        lines
    }

    /// The number of a diagram, if the element is one of several.
    pub fn part(&self, node: Node) -> Option<usize> {
        let sheet = node.parent().filter(|p| Some(p.id()) == self.sheet)?;
        // As few as there may be diagrams.
        sheet.children().filter(Node::is_element).position(|n| n == node)
    }

    /// `None`: the element says nothing about it. 0: what it says is of no use.
    pub fn of(&self, node: Node, part: usize) -> Option<u32> {
        let told = node.attribute("data-source-line");
        let name = node.attribute("data-qualified-name");
        let ends = ends(node);
        if told.is_none() && name.is_none() && ends.is_none() {
            return None;
        }
        let its = self.parts.get(part)?;
        let told = told.and_then(|l| l.parse::<u32>().ok()).and_then(|l| l.checked_add(1));
        // `outer.inner`: the text may have only the last word.
        let last = name.and_then(|n| n.rsplit_once('.')).map(|n| n.1);
        let names: Vec<&str> = name.into_iter().chain(last).collect();
        let name_of = |id: &str| {
            let name = *self.names.get(&(part, id))?;
            Some(name.rsplit_once('.').map_or(name, |n| n.1))
        };
        let ends = ends.and_then(|(a, b)| name_of(a).zip(name_of(b)));
        let turn = node.attribute("id").and_then(|id| self.turns.get(&(part, own(id)))).copied().unwrap_or(0);
        Some(its.find(told, &names, ends, turn).unwrap_or(0))
    }

    /// Of words in a picture, each with the number of its diagram: as many answers, 0 for no line.
    pub fn with_words(&self, texts: &[(usize, &str)]) -> Vec<u32> {
        let mut same: HashMap<(usize, &str), Vec<usize>> = HashMap::new();
        for (i, text) in texts.iter().enumerate() {
            same.entry(*text).or_default().push(i);
        }
        let mut out = vec![0; texts.len()];
        for ((part, text), places) in same {
            let Some(part) = self.parts.get(part) else { continue };
            // Days of a calendar are not in the text.
            if part.is_gantt && !text.contains(char::is_alphabetic) {
                continue;
            }
            let lines: Vec<u32> = part.with(text).collect();
            match lines[..] {
                [one] => places.iter().for_each(|p| out[*p] = one),
                _ if lines.len() == places.len() => places.iter().zip(lines).for_each(|(p, l)| out[*p] = l),
                _ => {}
            }
        }
        out
    }
}

fn ends<'a>(node: Node<'a, '_>) -> Option<(&'a str, &'a str)> {
    node.attribute("data-entity-1").zip(node.attribute("data-entity-2"))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `inside`: elements, each on its own; the answer has a line for each.
    #[track_caller]
    fn check(text: &str, inside: &str, want: &[u32]) {
        let file = format!("<svg xmlns=\"http://www.w3.org/2000/svg\">{inside}</svg>");
        let document = roxmltree::Document::parse(&file).unwrap();
        let root = document.root_element();
        let lines = Lines::new(root, text);
        let mut part = 0;
        let mut got = Vec::new();
        for node in root.descendants().filter(|n| n.is_element() && *n != root) {
            part = lines.part(node).unwrap_or(part);
            got.extend(lines.of(node, part));
        }
        assert_eq!(got, want, "{text}");
    }

    fn entity(id: u32, name: &str, line: u32) -> String {
        format!(r#"<g data-qualified-name="{name}" id="ent{id}" data-source-line="{line}"/>"#)
    }

    fn arrow(id: u32, a: u32, b: u32, line: u32) -> String {
        format!(r#"<g data-entity-1="ent{a}" data-entity-2="ent{b}" id="lnk{id}" data-source-line="{line}"/>"#)
    }

    #[test]
    fn a_plain_text() {
        check(
            "@startuml\nclass A\nclass B\nA --> B",
            &(entity(1, "A", 1) + &entity(2, "B", 2) + &arrow(3, 1, 2, 3)),
            &[2, 3, 4],
        );
        check("class A\r\nclass B", &(entity(1, "A", 0) + &entity(2, "B", 1) + &entity(3, "C", 2)), &[1, 2, 0]);
        check("class A", r#"<g data-source-line="x"/><g data-source-line="4294967295"/><g/>"#, &[0, 0]);
    }

    #[test]
    fn a_library() {
        let text = "@startuml\n!include <C4/C4_Container>\n' Person(u)\nPerson(u, \"The, (user)\")\n\
                    System_Boundary(b, \"All\") {\nContainer($alias=\"web\", $label=\"Web\")\n}\n\
                    Rel(u, web, \"Uses\")\nBiRel(web, u, \"Again\")\nRelIndex(3, u, web, \"More\")";
        let all = [
            entity(1, "u", 700),
            entity(2, "b", 7),
            entity(3, "b.web", 2),
            entity(4, "other", 3),
            arrow(12, 1, 3, 90),
            arrow(9, 3, 1, 90),
            arrow(11, 1, 3, 90),
        ];
        check(text, &all.concat(), &[4, 5, 6, 0, 10, 8, 9]);
    }

    #[test]
    fn a_procedure() {
        let text = "!procedure $box($a)\nclass $a\n!endprocedure\nclass A\n$box(B)\n$link(A, B)\nB --> A";
        let all = [entity(1, "A", 3), entity(2, "B", 1), arrow(3, 1, 2, 1), arrow(4, 2, 1, 6)];
        check(text, &all.concat(), &[4, 5, 6, 7]);
    }

    #[test]
    fn several_diagrams() {
        let text = "@startuml\nclass A\n@enduml\n\n@startuml\n!include <C4/C4>\nPerson(A)\n@enduml";
        let second = entity(1, "A", 50).replace("id=\"", "id=\"d1-");
        check(text, &format!("<svg>{}</svg><svg>{second}</svg>", entity(1, "A", 1)), &[2, 7]);
    }

    #[test]
    fn words() {
        let text = "@startuml\nstart\n:Do it;\n:Do it now;\nif (ok?) then (yes)\n:One\\nTwo;\n:Same;\n:Same;\n' Secret\n:Да;\n@enduml";
        let document = roxmltree::Document::parse("<svg/>").unwrap();
        let lines = Lines::new(document.root_element(), text);
        let texts = ["Do it now", "Do it", "Do it", "yes", "ok?", "Two", "Same", "Same", "Secret", "Да", "ye", "", "?"];
        let texts: Vec<_> = texts.iter().map(|t| (0, *t)).collect();
        assert_eq!(lines.with_words(&texts), [4, 3, 4, 5, 5, 6, 7, 8, 0, 10, 0, 0, 0]);
        assert_eq!(lines.with_words(&[(0, "Same"), (7, "yes")]), [0, 0]);
    }

    #[test]
    fn calls() {
        let is = |line, name, values: &[&str]| assert_eq!(call(line), Some((name, values.to_vec())), "{line}");
        is(" Person(u, \"a, (b\", f(1, 2)) {", "Person", &["u", "\"a, (b\"", "f(1, 2)"]);
        is("$x()", "$x", &[""]);
        assert!(["A -> B", "(x)", "", "$", "f(x", ":Do (it);"].iter().all(|l| call(l).is_none()));
    }

    /// One line of the largest text, and as many different words as there may be.
    #[test]
    fn there_is_a_limit() {
        let start = crate::clock::thread_time();
        let text = format!("!include x\n{}", (0..30_000).map(|i| format!("w{i} ")).collect::<String>());
        let all: String = (0..20_000).map(|i| entity(i, &format!("w{i}"), 700)).collect();
        let file = format!("<svg xmlns=\"http://www.w3.org/2000/svg\">{all}</svg>");
        let document = roxmltree::Document::parse(&file).unwrap();
        let lines = Lines::new(document.root_element(), &text);
        let found = document.descendants().filter(|n| lines.of(*n, 0) == Some(2)).count();
        assert!(found > 0 && found < 20_000, "{found}");
        let took = crate::clock::thread_time() - start;
        assert!(took < std::time::Duration::from_secs(5), "{took:?}");
    }

    #[test]
    fn the_time_grows_with_the_text() {
        crate::clock::linear(
            "elements and words",
            1000,
            |n| (0..n).map(|i| format!("class A{i}\n")).collect::<String>(),
            |text| {
                let all: String = split(text).enumerate().map(|(i, l)| entity(i as u32, l, 1)).collect();
                let file = format!("<svg xmlns=\"http://www.w3.org/2000/svg\">{all}</svg>");
                let document = roxmltree::Document::parse(&file).unwrap();
                let lines = Lines::new(document.root_element(), &format!("!include x\n{text}"));
                for node in document.descendants() {
                    std::hint::black_box(lines.of(node, 0));
                }
                let words: Vec<_> = split(text).map(|l| (0, l)).collect();
                std::hint::black_box(lines.with_words(&words));
            },
        );
    }
}
