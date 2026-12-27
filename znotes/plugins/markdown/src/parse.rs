//! Markdown dialect of every mode (CommonMark + GFM) and positions of its nodes in the document.

use comrak::arena_tree::NodeEdge;
use comrak::nodes::{Node, NodeValue, Sourcepos};
use comrak::options::BrokenLinkReference;
use comrak::{parse_document, Anchorizer, Arena, Options, ResolvedReference};
use core::ops::Range;
use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::Arc;
use znotes_plugin::{Range16, TextIndex};

/// CommonMark with tables, task lists, strikethrough, autolinks and a YAML block at the top of the file.
pub fn options() -> Options<'static> {
    let mut o = Options::default();
    o.extension.strikethrough = true;
    o.extension.table = true;
    o.extension.autolink = true;
    o.extension.tasklist = true;
    o.extension.front_matter_delimiter = Some("---".into());
    o
}

// ---- The document ------------------------------------------------------------------------------------------

/// Marks of a highlight.
pub const HIGHLIGHT: &str = "==";
/// The parser takes it for `:` of a definition. Here it is always a text.
const TILDE: &str = "~";
/// How many times a document may be parsed. Random texts need up to two.
const ROUNDS: usize = 4;
/// Marks next to a mark are looked through up to here.
const NEAR: usize = 100;
/// What stands for a mark that is a text, while the document is parsed again. As long as the mark, so that no place in
/// the document moves, and of the same kind for the marks next to it: `=` is a punctuation character.
const FOR_HIGHLIGHT: core::ops::RangeInclusive<char> = '\u{700}'..='\u{70d}';
const FOR_TILDE: core::ops::RangeInclusive<char> = '\u{1}'..='\u{8}';

/// The document as every mode sees it. The parser has the rest of the syntax too, but reads too much in ordinary texts:
/// in `a==b and c==d` it would highlight `b and c`. Marks that are wrong by the rules below are hidden from it, and the
/// document is parsed again.
///
/// - `==` right after a letter or a digit and `==` right before one are marks only with nothing but letters and digits
///   between them;
/// - `~ text` is never a definition.
pub fn parse<'a>(arena: &'a Arena<'a>, text: &str) -> Node<'a> {
    let mut o = options();
    // An ordinary document takes no more time than without them.
    o.extension.highlight = text.contains(HIGHLIGHT);
    o.extension.description_lists = has_definition(text);
    let root = parse_document(arena, text, &o);
    if !o.extension.highlight && !o.extension.description_lists || !has_new(root) {
        return root;
    }
    parse_by_rules(arena, text, root, &mut o).unwrap_or_else(|| {
        o.extension.highlight = false;
        o.extension.description_lists = false;
        parse_document(arena, text, &o)
    })
}

/// `None`: too many rounds, or nothing to put in place of the marks.
fn parse_by_rules<'a>(arena: &'a Arena<'a>, text: &str, first: Node<'a>, o: &mut Options) -> Option<Node<'a>> {
    let lines = line_starts(text);
    let mut wrong = wrong_marks(first, text, &lines);
    if wrong.is_empty() {
        return Some(first);
    }
    let (mut highlight, mut tilde) = (FOR_HIGHLIGHT, FOR_TILDE);
    let absent = |c: &char| {
        let mut found = text.contains(*c);
        // An entity may have made it.
        each_string(first, |s| found |= s.contains(*c));
        !found
    };
    let (highlight, tilde) = (highlight.find(absent)?.to_string(), tilde.find(absent)?.to_string());
    let restore = {
        let (highlight, tilde) = (highlight.clone(), tilde.clone());
        move |s: &str| s.replace(&highlight, HIGHLIGHT).replace(&tilde, TILDE)
    };
    // The definition `[a==b]: u` is not in the text of a paragraph, and its name stays as it is.
    let mut links = HashMap::new();
    for n in first.descendants() {
        if let NodeValue::Link(l) | NodeValue::Image(l) = &n.data.borrow().value {
            if let Some(name) = l.reference.as_ref().filter(|r| r.contains(HIGHLIGHT) || r.contains(TILDE)) {
                links.entry(name.clone()).or_insert_with(|| (l.url.clone(), l.title.clone()));
            }
        }
    }
    let name = restore.clone();
    o.parse.broken_link_callback = Some(Arc::new(move |link: BrokenLinkReference| {
        let (url, title) = links.get(&name(link.normalized))?;
        Some(ResolvedReference::new(url.clone(), title.clone()))
    }));
    let mut masked = text.to_string();
    for _ in 1..ROUNDS {
        for (at, mark) in wrong {
            masked.replace_range(at..at + mark.len(), if mark == TILDE { &tilde } else { &highlight });
        }
        let root = parse_document(arena, &masked, o);
        wrong = wrong_marks(root, &masked, &lines);
        if wrong.is_empty() {
            each_string(root, |s| {
                if s.contains(&highlight) || s.contains(&tilde) {
                    *s = Cow::Owned(restore(s));
                }
            });
            return Some(root);
        }
    }
    None
}

/// There may be a line that starts with `:` and a space, after the marks of quotes and lists.
fn has_definition(text: &str) -> bool {
    let bytes = text.as_bytes();
    text.match_indices(':').any(|(at, _)| {
        matches!(bytes.get(at + 1), None | Some(b' ' | b'\t' | b'\r' | b'\n'))
            && bytes[..at]
                .iter()
                .rfind(|b| !matches!(b, b' ' | b'\t'))
                .is_none_or(|b| matches!(b, b'\r' | b'\n' | b'>' | b'-' | b'+' | b'*' | b'.' | b')' | b':'))
    })
}

fn has_new(root: Node) -> bool {
    root.descendants().any(|n| matches!(n.data.borrow().value, NodeValue::Highlight | NodeValue::DescriptionDetails))
}

/// Everything in the document that comes from its text.
fn each_string(root: Node, mut change: impl FnMut(&mut Cow<'static, str>)) {
    let mut with = |s: &mut String| {
        let mut text = Cow::Owned(std::mem::take(s));
        change(&mut text);
        *s = text.into_owned();
    };
    for n in root.descendants() {
        match &mut n.data.borrow_mut().value {
            NodeValue::Text(t) => {
                let mut text = std::mem::take(t).into_owned();
                with(&mut text);
                *t = text.into();
            }
            NodeValue::Code(c) => with(&mut c.literal),
            NodeValue::HtmlInline(h) | NodeValue::Raw(h) | NodeValue::FrontMatter(h) => with(h),
            NodeValue::HtmlBlock(h) => with(&mut h.literal),
            NodeValue::CodeBlock(c) => {
                with(&mut c.info);
                with(&mut c.literal);
            }
            NodeValue::Link(l) | NodeValue::Image(l) => {
                with(&mut l.url);
                with(&mut l.title);
                l.reference.iter_mut().for_each(&mut with);
            }
            _ => {}
        }
    }
}

/// Letters and digits, also with a separate accent: macOS writes `й` in names of files as two characters.
pub fn is_word(c: char) -> bool {
    c.is_alphanumeric() || ('\u{300}'..='\u{36f}').contains(&c)
}

/// `==` in the text of a paragraph, a heading or a cell.
struct Mark {
    at: usize,
    opens: bool,
    closes: bool,
    /// Right after a letter or a digit.
    after_word: bool,
    /// Right before one.
    before_word: bool,
    /// Where the letters and digits after it end.
    word_end: usize,
}

impl Mark {
    fn new(text: &str, at: usize) -> Mark {
        let end = at + HIGHLIGHT.len();
        // By the rules of `*`. Other marks of this kind next to it do not count, as in the parser.
        let near = |c: &char| !matches!(c, '=' | '~');
        let before = text[..at].chars().rev().take(NEAR).find(near).unwrap_or('\n');
        let after = text[end..].chars().take(NEAR).find(near).unwrap_or('\n');
        let sign = |c: char| !is_word(c) && !c.is_whitespace() && !c.is_control();
        let word = |c: Option<char>| c.is_some_and(is_word);
        let rest = &text[end..];
        Mark {
            at,
            opens: !after.is_whitespace() && (!sign(after) || before.is_whitespace() || sign(before)),
            closes: !before.is_whitespace() && (!sign(before) || after.is_whitespace() || sign(after)),
            after_word: word(text[..at].chars().next_back()),
            before_word: word(rest.chars().next()),
            word_end: end + rest.find(|c| !is_word(c)).unwrap_or(rest.len()),
        }
    }

    fn pairs_with(&self, close: &Mark) -> bool {
        !(self.after_word && close.before_word) || self.word_end == close.at
    }
}

/// Whether `==` around `inner` will be read as a highlight.
pub fn highlights(text: &str, inner: &Range<usize>) -> bool {
    let word = |c: Option<char>| c.is_some_and(is_word);
    !(word(text[..inner.start].chars().next_back()) && word(text[inner.end..].chars().next()))
        || text[inner.clone()].chars().all(is_word)
}

/// Marks that must be a text, with their places. The parser pairs a mark with the nearest one before it, whatever is
/// between them: in a block with a wrong pair the others may be wrong too, so all the marks there are paired again.
fn wrong_marks(root: Node, text: &str, lines: &[usize]) -> Vec<(usize, &'static str)> {
    let bytes = |p: Sourcepos| {
        let at = |line: usize, column: usize| lines.get(line.max(1) - 1).map_or(usize::MAX, |l| l + column);
        at(p.start.line, p.start.column.max(1) - 1)..at(p.end.line, p.end.column)
    };
    let is = |at: usize, mark: &str| text.get(at..).is_some_and(|t| t.starts_with(mark));
    let mut out = Vec::new();
    // Marks of the current block: outside of links and in each open link, where they are paired on their own.
    let mut open: Vec<Vec<Mark>> = Vec::new();
    let mut done: Vec<Vec<Mark>> = Vec::new();
    let mut wrong = false;
    let mut edges = root.traverse();
    while let Some(edge) = edges.next() {
        let (n, enter) = match edge {
            NodeEdge::Start(n) => (n, true),
            NodeEdge::End(n) => (n, false),
        };
        let data = n.data.borrow();
        let r = bytes(data.sourcepos);
        match &data.value {
            NodeValue::DescriptionDetails if enter && is(r.start, TILDE) => out.push((r.start, TILDE)),
            NodeValue::Paragraph | NodeValue::Heading(_) | NodeValue::TableCell if enter => open.push(Vec::new()),
            NodeValue::Paragraph | NodeValue::Heading(_) | NodeValue::TableCell => {
                done.extend(open.pop());
                let done = std::mem::take(&mut done);
                if std::mem::take(&mut wrong) {
                    done.iter().for_each(|marks| unpaired(marks, &mut out));
                }
            }
            // The text of a bare address has no marks.
            NodeValue::Link(_) if enter && !is(r.start, "[") => {
                edges.by_ref().find(|e| matches!(e, NodeEdge::End(e) if e.same_node(n)));
            }
            NodeValue::Link(_) | NodeValue::Image(_) if enter => open.push(Vec::new()),
            NodeValue::Link(_) | NodeValue::Image(_) => done.extend(open.pop()),
            NodeValue::Highlight => {
                let at = if enter { r.start } else { r.end.saturating_sub(HIGHLIGHT.len()) };
                if !is(at, HIGHLIGHT) {
                    continue;
                }
                let mark = Mark::new(text, at);
                if enter && r.end <= text.len() && !mark.pairs_with(&Mark::new(text, r.end - HIGHLIGHT.len())) {
                    wrong = true;
                    out.push((at, HIGHLIGHT));
                }
                open.last_mut().into_iter().for_each(|o| o.push(Mark::new(text, at)));
            }
            NodeValue::Text(_) if enter => {
                let (Some(source), Some(marks)) = (text.get(r.clone()), open.last_mut()) else { continue };
                marks.extend(runs(source).map(|at| Mark::new(text, r.start + at)));
            }
            _ => {}
        }
    }
    out.sort_unstable();
    out.dedup();
    out
}

/// Places of `==`. Three `=` in a row are not a mark, and after a backslash the first one does not count.
fn runs(source: &str) -> impl Iterator<Item = usize> + '_ {
    let bytes = source.as_bytes();
    let mut from = 0;
    core::iter::from_fn(move || loop {
        let start = from + source[from..].find('=')?;
        let count = bytes[start..].iter().take_while(|b| **b == b'=').count();
        from = start + count;
        let slashes = bytes[..start].iter().rev().take_while(|b| **b == b'\\').count();
        let escaped = slashes % 2;
        if count - escaped == HIGHLIGHT.len() {
            return Some(start + escaped);
        }
    })
}

/// Pairs marks as the parser does, but only by the rule. The rest goes to `out`.
fn unpaired(marks: &[Mark], out: &mut Vec<(usize, &'static str)>) {
    // Open ones, each with the place in this list of the last one, itself included, that any mark can close.
    let mut open: Vec<(&Mark, Option<usize>)> = Vec::new();
    let mut paired = Vec::new();
    for mark in marks {
        let pair = open.last().filter(|_| mark.closes).and_then(|(last, free)| {
            if last.pairs_with(mark) {
                Some(open.len() - 1)
            } else {
                *free
            }
        });
        if let Some(pair) = pair {
            paired.extend([open[pair].0.at, mark.at]);
            open.truncate(pair);
        } else if mark.opens {
            let free = if mark.after_word { open.last().and_then(|o| o.1) } else { Some(open.len()) };
            open.push((mark, free));
        }
    }
    paired.sort_unstable();
    let alone = marks.iter().filter(|m| (m.opens || m.closes) && paired.binary_search(&m.at).is_err());
    out.extend(alone.map(|m| (m.at, HIGHLIGHT)));
}

// ---- Places in it ------------------------------------------------------------------------------------------

/// Where the heading that `#name` leads to starts. Names are made as on GitHub.
pub fn heading(text: &str, name: &str) -> Option<u32> {
    let arena = Arena::new();
    let root = parse(&arena, text);
    let mut names = Anchorizer::new();
    let mut like = None; // the same but for the case
    for n in root.descendants() {
        if !matches!(n.data.borrow().value, NodeValue::Heading(_)) {
            continue;
        }
        let (id, at) = (names.anchorize(&n.collect_text()), n.data.borrow().sourcepos);
        if id == name {
            like = Some(at);
            break;
        }
        if like.is_none() && id == name.to_lowercase() {
            like = Some(at);
        }
    }
    like.map(|at| SourceMap::new(text).range(at).start)
}

/// What the character between the brackets of a check box becomes after a click. `line` is the line up to the closing
/// bracket. `None`: this is not a check box, or it is not in the state `done` the reader saw.
pub fn toggled(line: &str, done: bool) -> Option<&'static str> {
    let (before, mark) = line.strip_suffix(']')?.rsplit_once('[')?;
    // Nothing but markers of quotes, lists and definitions.
    let markers = before.chars().all(|c| c.is_ascii_digit() || " \t>-+*.):".contains(c));
    let was = match mark {
        " " => false,
        "x" | "X" => true,
        _ => return None,
    };
    (markers && !before.trim().is_empty() && was == done).then_some(if done { " " } else { "x" })
}

/// Converts positions of the parser (1-based lines, 1-based UTF-8 columns) into UTF-16 ranges of the document.
pub struct SourceMap {
    pub index: TextIndex,
    /// Byte offset of every line. As for the parser, a line ends with LF, CRLF or CR.
    pub lines: Vec<usize>,
}

impl SourceMap {
    pub fn new(text: &str) -> Self {
        SourceMap { index: TextIndex::new(text), lines: line_starts(text) }
    }

    /// The end of a position is the first byte of its last character.
    pub fn range(&self, p: Sourcepos) -> Range16 {
        self.index.range16(self.bytes(p))
    }

    pub fn bytes(&self, p: Sourcepos) -> Range<usize> {
        self.byte(p.start.line, p.start.column.max(1) - 1)..self.byte(p.end.line, p.end.column)
    }

    fn byte(&self, line: usize, column: usize) -> usize {
        self.lines.get(line.max(1) - 1).map_or(usize::MAX, |l| l + column)
    }
}

fn line_starts(text: &str) -> Vec<usize> {
    let bytes = text.as_bytes();
    let ends = |i: &usize| bytes[*i] == b'\n' || bytes[*i] == b'\r' && bytes.get(i + 1) != Some(&b'\n');
    core::iter::once(0).chain((0..bytes.len()).filter(ends).map(|i| i + 1)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Source text of every node of the wanted kind.
    fn sources(text: &str, want: fn(&NodeValue) -> bool) -> Vec<String> {
        let arena = Arena::new();
        let root = parse(&arena, text);
        let map = SourceMap::new(text);
        let utf16: Vec<u16> = text.encode_utf16().collect();
        root.descendants()
            .filter(|n| want(&n.data.borrow().value))
            .map(|n| {
                let r = map.range(n.data.borrow().sourcepos);
                String::from_utf16(&utf16[r.start as usize..r.end() as usize]).unwrap()
            })
            .collect()
    }

    #[test]
    fn positions_in_cyrillic_and_emoji() {
        let text = "Привет 😀 **мир 👋🏽** и `код`\n\n- пункт\n  - ещё **жир**\n\n| а😀 | б |\n|--|--|\n| в | *г😀* |\n";
        assert_eq!(sources(text, |v| matches!(v, NodeValue::Strong(_))), ["**мир 👋🏽**", "**жир**"]);
        assert_eq!(sources(text, |v| matches!(v, NodeValue::Code(_))), ["`код`"]);
        assert_eq!(sources(text, |v| matches!(v, NodeValue::Emph(_))), ["*г😀*"]);
        assert_eq!(sources(text, |v| matches!(v, NodeValue::Paragraph))[0], "Привет 😀 **мир 👋🏽** и `код`");
    }

    /// The same nodes in the same places with every kind of line break, and with all of them in one text.
    #[test]
    fn positions_with_every_line_break() {
        let text = "---\na: б\n---\n# 😀 **мир**\n\nя **b**\n  и *к\nд*\n\n> - **x**\n>\n>   `ё`\n\n|a|**я**|\n|-|-|\n|1|*2*|\n\n**я**\n";
        let marked = |v: &NodeValue| matches!(v, NodeValue::Strong(_) | NodeValue::Emph(_) | NodeValue::Code(_));
        let want = ["**мир**", "**b**", "*к\nд*", "**x**", "`ё`", "**я**", "*2*", "**я**"];
        assert_eq!(sources(text, marked), want);
        for eol in ["\r", "\r\n"] {
            assert_eq!(sources(&text.replace('\n', eol), marked), want.map(|w| w.replace('\n', eol)), "{eol:?}");
        }
        let mut breaks = ["\r", "\n", "\r\n"].into_iter().cycle();
        let mixed: String = text.split_inclusive('\n').map(|l| l.replace('\n', breaks.next().unwrap())).collect();
        let got: Vec<_> = sources(&mixed, marked).iter().map(|s| s.replace("\r\n", "\n").replace('\r', "\n")).collect();
        assert_eq!(got, want);
        assert_eq!(SourceMap::new("a\r\r\nb\n\rc\r").lines, [0, 2, 4, 6, 7, 9]);
    }

    fn highlighted(text: &str) -> Vec<String> {
        sources(text, |v| matches!(v, NodeValue::Highlight))
    }

    fn definitions(text: &str) -> Vec<String> {
        sources(text, |v| matches!(v, NodeValue::DescriptionDetails))
    }

    /// `==` in ordinary texts is not a mark.
    #[test]
    fn comparisons_are_not_highlighted() {
        for text in [
            "a == b and c == d",
            "a==b and c==d",
            "a==b&&c==d",
            "a==1.0,b==2.0",
            "x==1",
            "if a==b or c==d or e==f or g==h: pass",
            "a==`b` c==d",
            "a==b\nc==d",
            "сл==ово дру==гое",
            "a==_b_==c",
            "==== === =====",
            "\\==a==",
            "== a ==",
            "=a= =b=",
        ] {
            assert_eq!(highlighted(text), [""; 0], "{text}");
            assert_eq!(highlighted(&format!("- [{text}](u)\n\n|x|\n|-|\n|{}|", text.replace('\n', " "))), [""; 0]);
        }
    }

    #[test]
    fn highlights_are_found() {
        for (text, want) in [
            ("==я==", vec!["==я=="]),
            ("сл==о==во", vec!["==о=="]),
            ("сло==во==", vec!["==во=="]),
            ("==сло==во", vec!["==сло=="]),
            ("==a **b**==", vec!["==a **b**=="]),
            ("==a\nb== ==c d==", vec!["==a\nb==", "==c d=="]),
            ("# ==a b==", vec!["==a b=="]),
            ("[==a b==](u) ![==c==](u)", vec!["==a b==", "==c=="]),
            ("|==a b==|\n|-|\n|==c==|", vec!["==a b==", "==c=="]),
            ("==a ==b== c==", vec!["==a ==b== c==", "==b=="]),
            ("==«a»==", vec!["==«a»=="]),
            // A letter with an accent of its own.
            ("a==и\u{306}==b", vec!["==и\u{306}=="]),
            // Next to marks that are a text.
            ("a==b and c==d, ==e f==", vec!["==e f=="]),
            ("==e f== a==b and c==d", vec!["==e f=="]),
            ("a==b c==d e==", vec!["==d e=="]),
            ("a==b [==c d==](u) e==f", vec!["==c d=="]),
            ("a==b c==d\n\n==e f==", vec!["==e f=="]),
        ] {
            assert_eq!(highlighted(text), want, "{text}");
        }
    }

    /// Marks that are a text do not take away other marks, and come back wherever they were.
    #[test]
    fn marks_that_are_a_text() {
        let both = |text: &str| {
            let arena = Arena::new();
            let new = parse(&arena, text);
            let old = parse_document(&arena, text, &options());
            assert_eq!(format!("{new:?}"), format!("{old:?}"), "{text:?}");
        };
        for text in [
            "a==b *c==d* e",
            "a==b `c==d` <i t=\"e==f\"> \\==g h==i",
            "a==b www.a.b/?c==d&e==f g==h",
            "[a==b c==d]\n\n[a==b c==d]: /u \"e==f\"",
            "[x][a==b c==d] y==z ![a==b c==d]\n\n[A==b c==D]: /u?e==f",
            "a==b c==d &#1792; &#1; \u{700}",
            "a==b c==d\n===\n\n|a==b c==d|\n|-|\n|e==\\|f g==h|",
            "a\n~ b\n~ c",
        ] {
            both(text);
        }
        // Together with a real definition.
        for text in ["a\n~ b c\n\n: d", "a\n\n~ b\n\n: d\n\n> e\n> ~ f"] {
            assert_eq!(definitions(text), [": d"], "{text:?}");
            let arena = Arena::new();
            each_string(parse(&arena, text), |s| assert!(!s.contains(char::is_control), "{text:?} {s:?}"));
        }
    }

    #[test]
    fn definition_lists() {
        for (text, want) in [
            ("a\n: b", vec![": b"]),
            ("a\n\n: b\n\n: c", vec![": b", ": c"]),
            ("a\n: b\n\n  c\nd", vec![": b\n\n  c\nd"]),
            ("> a\n> : b\n> : c", vec![": b", ": c"]),
            ("- a\n  : b\n    : c", vec![": b\n    : c", ": c"]),
            ("a\n:\tb", vec![":\tb"]),
            ("a\n:", vec![":"]),
            ("a\n: b\n  : c", vec![": b\n  : c", ": c"]),
            // Not definitions.
            (": a", vec![]),
            ("# a\n: b", vec![]),
            ("a\n:b", vec![]),
            ("a\n\\: b", vec![]),
            ("a: b\nc :", vec![]),
            ("Дистанция\n~ 5 км", vec![]),
            ("Дистанция\n\n~ 5 км\n~ 6 км", vec![]),
        ] {
            assert_eq!(definitions(text), want, "{text:?}");
        }
    }

    /// The rules hold in any text, no mark of the second parsing is left, and the texts of nodes are in the document.
    #[test]
    fn random_marks() {
        const PIECES: [&str; 24] = [
            "==", "==", "==", "==", "a", "б", " ", " ", ".", "=", "*", "**", "`", "[", "](u)", "\n", "\n\n", "~ ",
            "\n~ ", "\n: ", ": ", "~", "\\", "> ",
        ];
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos() as u64;
        let mut state = std::env::var("SEED").map_or(now, |s| s.parse().unwrap());
        println!("SEED={state}");
        let mut random = |n: usize| {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (state >> 33) as usize % n
        };
        let (mut marks, mut refused) = (0, 0);
        for _ in 0..20_000 {
            let text: String = (0..random(16) + 1).map(|_| PIECES[random(PIECES.len())]).collect();
            let arena = Arena::new();
            let root = parse(&arena, &text);
            each_string(root, |s| assert!(!s.contains(|c| FOR_HIGHLIGHT.contains(&c) || FOR_TILDE.contains(&c))));
            assert!(wrong_marks(root, &text, &line_starts(&text)).is_empty(), "{text:?}");
            let found = has_new(root);
            marks += usize::from(found);
            let all = {
                let mut o = options();
                (o.extension.highlight, o.extension.description_lists) = (true, true);
                parse_document(&arena, &text, &o)
            };
            let count = |root: Node| {
                root.descendants().filter(|n| matches!(n.data.borrow().value, NodeValue::Highlight)).count()
            };
            // With right marks alone the document is as the parser reads it.
            if wrong_marks(all, &text, &line_starts(&text)).is_empty() {
                assert_eq!(count(all), count(root), "{text:?}");
            } else {
                refused += usize::from(!found);
            }
        }
        assert!(marks > 2_000 && refused > 200, "{marks} {refused}");
    }

    /// FR-S15: names of headings as on GitHub.
    #[test]
    fn headings_by_name() {
        let text =
            "😀\n\n# Привет, *мир*!\n\n## A `b` c_d\n\nSame\n====\n\n> # Same\n\n# [Link](x) – 1.2\n\n```\n# no\n```\n";
        let at = |name| heading(text, name).map(|o| text.encode_utf16().skip(o as usize).take(6).collect::<Vec<_>>());
        for (name, start) in [
            ("привет-мир", "# Прив"),
            ("Привет-Мир", "# Прив"),
            ("a-b-c_d", "## A `"),
            ("same", "Same\n="),
            ("same-1", "# Same"),
            ("link--12", "# [Lin"),
        ] {
            assert_eq!(at(name).map(|u| String::from_utf16(&u).unwrap()).as_deref(), Some(start), "{name}");
        }
        for name in ["no", "same-2", "", "мир"] {
            assert_eq!(at(name), None, "{name}");
        }
    }

    /// FR-S7: only a check box, and only in the state that was on the page.
    #[test]
    fn check_boxes() {
        for line in ["- [ ]", "  * [ ]", "> 1. + [ ]", "12) [ ]", "-\t[ ]", ": - [ ]"] {
            assert_eq!(toggled(line, false), Some("x"), "{line}");
            assert_eq!(toggled(line, true), None, "{line}");
            for x in ["[x]", "[X]"] {
                assert_eq!(toggled(&line.replace("[ ]", x), true), Some(" "), "{line}");
            }
        }
        for line in ["", "]", "[ ]", "  [ ]", "text [ ]", "- a [x]", "- [y]", "- []", "- [ ] ", "- [xx]"] {
            assert_eq!((toggled(line, false), toggled(line, true)), (None, None), "{line}");
        }
    }
}
