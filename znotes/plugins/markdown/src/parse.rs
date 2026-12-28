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

/// CommonMark with tables, task lists, strikethrough (only `~~`, see `parse`), autolinks and a YAML block at the top of the file.
fn options() -> Options<'static> {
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
/// Marks of what is above and below the line. The parser takes the second one for `:` of a definition too, but here such
/// a one is always a text.
pub const SUPERSCRIPT: &str = "^";
pub const SUBSCRIPT: &str = "~";
/// How many times a document may be parsed. Before the last time all the marks of a block that is still wrong are hidden:
/// random texts need up to three.
const ROUNDS: usize = 5;
/// Marks next to a mark are looked through up to here.
const NEAR: usize = 100;
/// What stands for a mark that is a text, while the document is parsed again. As long as the mark, so that no place in
/// the document moves, and for `==` of the same kind for the marks next to it: `=` is a punctuation character.
const FOR_HIGHLIGHT: core::ops::RangeInclusive<char> = '\u{700}'..='\u{70d}';
const FOR_SUBSCRIPT: core::ops::RangeInclusive<char> = '\u{1}'..='\u{8}';
const FOR_SUPERSCRIPT: core::ops::RangeInclusive<char> = '\u{e}'..='\u{1b}';

/// The document as every mode sees it. The parser has the rest of the syntax too, but reads too much in ordinary texts:
/// in `a==b and c==d` it would highlight `b and c`, in `2^10 and 3^4` it would raise `10 and 3`. Marks that are wrong by
/// the rules below are hidden from it, and the document is parsed again.
///
/// - `==` right after a letter or a digit and `==` right before one are marks only with nothing but letters and digits
///   between them;
/// - `^` and `~` are marks one at a time, without a space between them and without a digit right after them. `~/` starts a
///   path, and `[^` a footnote;
/// - `~ text` is never a definition.
pub fn parse<'a>(arena: &'a Arena<'a>, text: &str) -> Node<'a> {
    let mut o = options();
    // An ordinary document takes no more time than without them.
    o.extension.highlight = text.contains(HIGHLIGHT);
    o.extension.superscript = text.contains(SUPERSCRIPT);
    // Without it one `~` would strike out.
    o.extension.subscript = text.contains(SUBSCRIPT);
    o.extension.description_lists = has_definition(text);
    let root = parse_document(arena, text, &o);
    let e = &o.extension;
    if !(e.highlight || e.superscript || e.subscript || e.description_lists) || !has_new(root) {
        return root;
    }
    parse_by_rules(arena, text, root, &mut o).unwrap_or_else(|| {
        o.extension.highlight = false;
        o.extension.superscript = false;
        o.extension.description_lists = false;
        parse_document(arena, text, &o)
    })
}

/// What stands for every kind of marks.
#[derive(Clone)]
struct Masks([(&'static str, String); 3]);

impl Masks {
    /// `None`: all that could stand for them is in the text.
    fn new(text: &str, root: Node) -> Option<Masks> {
        let absent = |c: &char| {
            let mut found = text.contains(*c);
            // An entity may have made it.
            if text.contains("&#") {
                each_string(root, |s| found |= s.contains(*c));
            }
            !found
        };
        let find = |mark, mut from: core::ops::RangeInclusive<char>| Some((mark, from.find(absent)?.to_string()));
        Some(Masks([
            find(HIGHLIGHT, FOR_HIGHLIGHT)?,
            find(SUPERSCRIPT, FOR_SUPERSCRIPT)?,
            find(SUBSCRIPT, FOR_SUBSCRIPT)?,
        ]))
    }

    fn of<'s>(&'s self, mark: &'s str) -> &'s str {
        self.0.iter().find(|m| m.0 == mark).map_or(mark, |m| &m.1)
    }

    /// The text with the marks back. `None`: they are there.
    fn restored(&self, s: &str) -> Option<String> {
        let hidden = self.0.iter().filter(|m| s.contains(&m.1));
        hidden.fold(None, |done: Option<String>, m| Some(done.as_deref().unwrap_or(s).replace(&m.1, m.0)))
    }
}

/// `None`: nothing to put in place of the marks.
fn parse_by_rules<'a>(arena: &'a Arena<'a>, text: &str, first: Node<'a>, o: &mut Options) -> Option<Node<'a>> {
    let lines = line_starts(text);
    let mut wrong = wrong_marks(first, text, &lines, false);
    if wrong.is_empty() {
        return Some(first);
    }
    let masks = Masks::new(text, first)?;
    // The definition `[a==b]: u` is not in the text of a paragraph, and its name stays as it is.
    let mut links = HashMap::new();
    for n in first.descendants() {
        if let NodeValue::Link(l) | NodeValue::Image(l) = &n.data.borrow().value {
            if let Some(name) = l.reference.as_ref().filter(|r| masks.0.iter().any(|m| r.contains(m.0))) {
                links.entry(name.clone()).or_insert_with(|| (l.url.clone(), l.title.clone()));
            }
        }
    }
    let names = masks.clone();
    o.parse.broken_link_callback = Some(Arc::new(move |link: BrokenLinkReference| {
        let name = names.restored(link.normalized);
        let (url, title) = links.get(name.as_deref().unwrap_or(link.normalized))?;
        Some(ResolvedReference::new(url.clone(), title.clone()))
    }));
    let mut masked = text.to_string();
    for round in 2..=ROUNDS {
        for (at, mark) in wrong {
            masked.replace_range(at..at + mark.len(), masks.of(mark));
        }
        let root = parse_document(arena, &masked, o);
        wrong = wrong_marks(root, &masked, &lines, round + 1 >= ROUNDS);
        if wrong.is_empty() {
            each_string(root, |s| {
                if let Some(restored) = masks.restored(s) {
                    *s = Cow::Owned(restored);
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
    use NodeValue::{DescriptionDetails, Highlight, Subscript, Superscript};
    root.descendants()
        .any(|n| matches!(n.data.borrow().value, Highlight | Superscript | Subscript | DescriptionDetails))
}

/// Everything in the document that comes from its text.
fn each_string(root: Node, mut change: impl FnMut(&mut Cow<'static, str>)) {
    for n in root.descendants() {
        let mut with = |s: &mut String| {
            let mut text = Cow::Owned(std::mem::take(s));
            change(&mut text);
            *s = text.into_owned();
        };
        match &mut n.data.borrow_mut().value {
            NodeValue::Text(t) => change(t),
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
                l.reference.iter_mut().for_each(with);
            }
            _ => {}
        }
    }
}

/// Letters and digits, also with a separate accent: macOS writes `й` in names of files as two characters.
pub fn is_word(c: char) -> bool {
    c.is_alphanumeric() || ('\u{300}'..='\u{36f}').contains(&c)
}

/// `==`, `^` or `~` in the text of a paragraph, a heading or a cell.
struct Mark {
    mark: &'static str,
    at: usize,
    opens: bool,
    closes: bool,
    /// Right after a letter or a digit.
    after_word: bool,
    /// Right before one.
    before_word: bool,
    /// Where the letters and digits after it end.
    word_end: usize,
    /// Only for `^` and `~`: where the last space before it is.
    space: Option<usize>,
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
            mark: HIGHLIGHT,
            at,
            opens: !after.is_whitespace() && (!sign(after) || before.is_whitespace() || sign(before)),
            closes: !before.is_whitespace() && (!sign(before) || after.is_whitespace() || sign(after)),
            after_word: word(text[..at].chars().next_back()),
            before_word: word(rest.chars().next()),
            word_end: end + rest.find(|c| !is_word(c)).unwrap_or(rest.len()),
            space: None,
        }
    }

    /// `^` or `~`.
    fn script(text: &str, at: usize, mark: &'static str, space: Option<usize>) -> Mark {
        let (left, right) = (&text[..at], &text[at + mark.len()..]);
        let (before, after) = (left.chars().next_back(), right.chars().next());
        // One of several in a row, but for the first of them after a backslash.
        let many = right.starts_with(mark) || left.strip_suffix(mark).is_some_and(|l| !ends_with_backslash(l));
        let is_text = |c: Option<char>| !many && c.is_some_and(|c| !c.is_whitespace());
        Mark {
            mark,
            at,
            opens: is_text(after) && !(mark == SUBSCRIPT && after == Some('/')),
            closes: is_text(before)
                && !after.is_some_and(|c| c.is_ascii_digit())
                && !(mark == SUPERSCRIPT && before == Some('[')),
            after_word: false,
            before_word: false,
            word_end: at,
            space,
        }
    }

    fn pairs_with(&self, close: &Mark) -> bool {
        if self.mark != HIGHLIGHT {
            return self.opens && close.closes && close.space.is_none_or(|s| s < self.at);
        }
        !(self.after_word && close.before_word) || self.word_end == close.at
    }
}

/// Whether `==` around `inner` will be read as a highlight.
pub fn highlights(text: &str, inner: &Range<usize>) -> bool {
    let word = |c: Option<char>| c.is_some_and(is_word);
    !(word(text[..inner.start].chars().next_back()) && word(text[inner.end..].chars().next()))
        || text[inner.clone()].chars().all(is_word)
}

/// The next character is escaped.
fn ends_with_backslash(text: &str) -> bool {
    text.bytes().rev().take_while(|b| *b == b'\\').count() % 2 == 1
}

/// Finds the last space before a place. Places come in their order, and the text is looked through once.
struct Spaces<'t> {
    text: &'t str,
    to: usize,
    last: Option<usize>,
}

impl Spaces<'_> {
    fn before(&mut self, at: usize) -> Option<usize> {
        if let Some(i) = self.text.get(self.to..at).and_then(|t| t.rfind(char::is_whitespace)) {
            self.last = Some(self.to + i);
        }
        self.to = self.to.max(at);
        self.last
    }
}

/// Marks that must be a text, with their places. The parser pairs a mark with the nearest one before it, whatever is
/// between them: in a block with a wrong pair the others may be wrong too, so all the marks there are paired again.
/// `all`: they are not, and none of them is a mark.
fn wrong_marks(root: Node, text: &str, lines: &[usize], all: bool) -> Vec<(usize, &'static str)> {
    let bytes = |p: Sourcepos| {
        let at = |line: usize, column: usize| lines.get(line.max(1) - 1).map_or(usize::MAX, |l| l + column);
        at(p.start.line, p.start.column.max(1) - 1)..at(p.end.line, p.end.column)
    };
    let is = |at: usize, mark: &str| text.get(at..).is_some_and(|t| t.starts_with(mark));
    let mut spaces = Spaces { text, to: 0, last: None };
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
            NodeValue::DescriptionDetails if enter && is(r.start, SUBSCRIPT) => out.push((r.start, SUBSCRIPT)),
            NodeValue::Paragraph | NodeValue::Heading(_) | NodeValue::TableCell if enter => open.push(Vec::new()),
            NodeValue::Paragraph | NodeValue::Heading(_) | NodeValue::TableCell => {
                done.extend(open.pop());
                let done = std::mem::take(&mut done);
                if std::mem::take(&mut wrong) {
                    if all {
                        out.extend(done.iter().flatten().map(|m| (m.at, m.mark)));
                    } else {
                        done.iter().for_each(|marks| unpaired(marks, &mut out));
                    }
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
            value @ (NodeValue::Superscript | NodeValue::Subscript) => {
                let kind = if matches!(value, NodeValue::Superscript) { SUPERSCRIPT } else { SUBSCRIPT };
                let at = if enter { r.start } else { r.end.saturating_sub(kind.len()) };
                if !is(at, kind) {
                    continue;
                }
                let mark = Mark::script(text, at, kind, spaces.before(at));
                if !enter && is(r.start, kind) && !Mark::script(text, r.start, kind, None).pairs_with(&mark) {
                    wrong = true;
                    out.push((r.start, kind));
                }
                if let Some(marks) = open.last_mut() {
                    marks.push(mark);
                }
            }
            NodeValue::Text(_) if enter => {
                let (Some(source), Some(marks)) = (text.get(r.clone()), open.last_mut()) else { continue };
                let first = marks.len();
                marks.extend(runs(source).map(|at| Mark::new(text, r.start + at)));
                for (at, c) in source.match_indices(['^', '~']) {
                    let (at, kind) = (r.start + at, if c == SUPERSCRIPT { SUPERSCRIPT } else { SUBSCRIPT });
                    // Two `~` strike out.
                    let twice = kind == SUBSCRIPT && (is(at + 1, kind) || text[..at].ends_with(kind));
                    if !ends_with_backslash(&text[..at]) && !twice {
                        marks.push(Mark::script(text, at, kind, spaces.before(at)));
                    }
                }
                marks[first..].sort_unstable_by_key(|m| m.at);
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
        let escaped = usize::from(ends_with_backslash(&source[..start]));
        if count - escaped == HIGHLIGHT.len() {
            return Some(start + escaped);
        }
    })
}

/// Pairs marks as the parser does, but only by the rules. The rest goes to `out`.
fn unpaired(marks: &[Mark], out: &mut Vec<(usize, &'static str)>) {
    const KINDS: [&str; 3] = [HIGHLIGHT, SUPERSCRIPT, SUBSCRIPT];
    // Open ones of every kind. For `==`, each with the place in its list of the last one, itself included, that any mark
    // can close.
    let mut open: [Vec<(&Mark, Option<usize>)>; 3] = Default::default();
    let mut paired = Vec::new();
    for mark in marks {
        let Some(kind) = KINDS.iter().position(|k| *k == mark.mark) else { continue };
        let same = &mut open[kind];
        let pair = same.last().filter(|_| mark.closes).and_then(|(last, free)| {
            if last.pairs_with(mark) {
                Some(same.len() - 1)
            } else {
                *free
            }
        });
        if let Some(pair) = pair {
            let start = same[pair].0.at;
            paired.extend([start, mark.at]);
            // Whatever is open between them has no pair any more.
            for list in &mut open {
                list.truncate(list.partition_point(|o| o.0.at < start));
            }
        } else if mark.opens {
            let free = match kind {
                0 if mark.after_word => same.last().and_then(|o| o.1),
                0 => Some(same.len()),
                _ => None,
            };
            same.push((mark, free));
        }
    }
    paired.sort_unstable();
    // `==` with spaces on both sides is a text for the parser as well.
    let read = |m: &&Mark| m.opens || m.closes || m.mark != HIGHLIGHT;
    let alone = marks.iter().filter(read).filter(|m| paired.binary_search(&m.at).is_err());
    out.extend(alone.map(|m| (m.at, m.mark)));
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
            let mut o = options();
            // One `~` does not strike out.
            o.extension.subscript = true;
            let old = parse_document(&arena, text, &o);
            assert_eq!(format!("{new:?}"), format!("{old:?}"), "{text:?}");
        };
        for text in [
            "a^b `c^d~` ~e <i t=\"f^g~\"> h \\^i j^k",
            "[a^b c^d ~e]\n\n[a^b c^d ~e]: /u \"g^h\"",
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

    fn scripts(text: &str) -> Vec<String> {
        sources(text, |v| matches!(v, NodeValue::Superscript | NodeValue::Subscript))
    }

    /// `^` and `~` in ordinary texts are not marks.
    #[test]
    fn carets_and_tildes_that_are_a_text() {
        for text in [
            "2^10 and 3^4",
            "2^10+3^4",
            "~5 min and ~10",
            "PATH=~/bin:~/go/bin",
            "~a b~",
            "^a b^",
            "\\^a^",
            "\\~a~",
            "C:\\PROGRA~1\\MICROS~2",
            "^^a^^ ^^ ^^^",
            "a^ b^ ~ ~",
            "[^a][^b] [^c]",
            "`a^b^` `~a~`",
            "a^b\nc^ ~d\ne~",
        ] {
            assert_eq!(scripts(text), [""; 0], "{text}");
            assert_eq!(scripts(&format!("- [{text}](u)\n\n|x|\n|-|\n|{}|", text.replace('\n', " "))), [""; 0]);
        }
        assert_eq!(scripts("https://a.b/~c~/d^e^ <https://a.b/~c~>"), [""; 0]);
    }

    #[test]
    fn scripts_are_found() {
        for (text, want) in [
            ("H~2~O", vec!["~2~"]),
            ("C~6~H~12~O~6~", vec!["~6~", "~12~", "~6~"]),
            ("x^2^", vec!["^2^"]),
            ("x^2^y^2^", vec!["^2^", "^2^"]),
            ("a^*b*^", vec!["^*b*^"]),
            ("a^b~c~^", vec!["^b~c~^", "~c~"]),
            ("Na^+^, и^й^", vec!["^+^", "^й^"]),
            ("\\^^a^", vec!["^a^"]),
            ("# x^2^\n\n|H~2~O|\n|-|\n|[x^2^](u)|", vec!["^2^", "~2~", "^2^"]),
            // Next to marks that are a text.
            ("2^10 and x^2^", vec!["^2^"]),
            ("~10 H~2~O", vec!["~2~"]),
            ("H~2~O ~10", vec!["~2~"]),
            ("2^10+3^4 [x^2^ 2^3 4^5](u) y^2^", vec!["^2^", "^2^"]),
            ("a==b and c==d H~2~O 2^3 4^ x^2^", vec!["~2~", "^2^"]),
            ("^a ~b^ c~2~", vec!["~2~"]),
        ] {
            assert_eq!(scripts(text), want, "{text}");
        }
    }

    /// Two `~` strike out, one never does.
    #[test]
    fn strikethrough_has_two_tildes() {
        let struck = |text| sources(text, |v| matches!(v, NodeValue::Strikethrough(_)));
        for (text, want) in [
            ("~~a~~", vec!["~~a~~"]),
            ("~~a~b~~", vec!["~~a~b~~"]),
            ("~~H~2~O~~", vec!["~~H~2~O~~"]),
            ("~a~ ~b c~ ~~~d~~~", vec![]),
        ] {
            assert_eq!(struck(text), want, "{text}");
        }
        assert_eq!(scripts("~~a~b~~"), [""; 0]);
        // Even when there is nothing to put in place of the marks.
        let all: String = FOR_SUBSCRIPT.collect();
        assert_eq!(struck(&format!("{all} ~a b~")), [""; 0]);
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
        const PIECES: [&str; 33] = [
            "==",
            "==",
            "==",
            "==",
            "a",
            "б",
            " ",
            " ",
            ".",
            "=",
            "*",
            "**",
            "`",
            "[",
            "](u)",
            "\n",
            "\n\n",
            "~ ",
            "\n~ ",
            "\n: ",
            ": ",
            "~",
            "\\",
            "> ",
            "^",
            "^",
            "^",
            "~",
            "~",
            "~~",
            "1",
            "/",
            "|\n|-|\n|",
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
            each_string(root, |s| {
                assert!(!s.contains(|c| FOR_HIGHLIGHT.contains(&c)
                    || FOR_SUBSCRIPT.contains(&c)
                    || FOR_SUPERSCRIPT.contains(&c)))
            });
            let wrong = |root| wrong_marks(root, &text, &line_starts(&text), false);
            assert!(wrong(root).is_empty(), "{text:?}");
            for s in sources(&text, |v| matches!(v, NodeValue::Superscript | NodeValue::Subscript)) {
                assert!(s.len() > 2 && !s.contains(char::is_whitespace), "{text:?} {s:?}");
            }
            let found = has_new(root);
            marks += usize::from(found);
            let all = {
                let mut o = options();
                (o.extension.highlight, o.extension.description_lists) = (text.contains(HIGHLIGHT), true);
                (o.extension.superscript, o.extension.subscript) = (true, true);
                parse_document(&arena, &text, &o)
            };
            let count = |root: Node| {
                use NodeValue::{Highlight, Subscript, Superscript};
                let marked = |n: &Node| matches!(n.data.borrow().value, Highlight | Superscript | Subscript);
                root.descendants().filter(marked).count()
            };
            // With right marks alone the document is as the parser reads it.
            if wrong(all).is_empty() {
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
