//! Markdown dialect of every mode (CommonMark + GFM) and positions of its nodes in the document.

use crate::directives;
use comrak::arena_tree::NodeEdge;
use comrak::nodes::{Node, NodeValue, Sourcepos};
use comrak::options::BrokenLinkReference;
use comrak::{parse_document, try_parse_document, Anchorizer, Arena, Options, ResolvedReference};
use core::cell::Cell;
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
/// the document moves, and of the same kind for the marks next to it: `=` and `^` are punctuation characters. A single `~`
/// has no kind there.
const FOR_HIGHLIGHT: core::ops::RangeInclusive<char> = '\u{700}'..='\u{70d}';
const FOR_SUBSCRIPT: core::ops::RangeInclusive<char> = '\u{1}'..='\u{8}';
/// The parser reads none of these in the text of a paragraph.
const FOR_SUPERSCRIPT: [char; 3] = ['%', ',', '$'];
/// When all of them are in the document.
const FOR_SUPERSCRIPT_AT_LAST: core::ops::RangeInclusive<char> = '\u{e}'..='\u{1b}';

/// The document as every mode sees it. The parser has the rest of the syntax too, but reads too much in ordinary texts:
/// in `a==b and c==d` it would highlight `b and c`, in `2^10 and 3^4` it would raise `10 and 3`. Marks that are wrong by
/// the rules below are hidden from it, and the document is parsed again.
///
/// - `==` right after a letter or a digit and `==` right before one are marks only with nothing but letters and digits
///   between them;
/// - `^` and `~` are marks one at a time, without a space between them and without a digit right after them. `~/` starts a
///   path, and `[^` a footnote;
/// - `~ text` is never a definition.
///
/// Definitions of footnotes stay where they are written, also those that no reference leads to: lines of the document go
/// in their order. The name `{#name}` of a heading is not in its text, see `heading_name`.
///
/// `::: mermaid` is a fence of code (directives.rs).
///
/// `:name:` of an emoji is a `ShortCode` only where nothing is glued to it, see `refuse_emoji`.
pub fn parse<'a>(arena: &'a Arena<'a>, text: &str) -> Node<'a> {
    let reader = Reader { tables: Cell::new(true) };
    let blocks = directives::blocks(text, |text, see| see(reader.look(&Arena::new(), text)));
    let mut root = reader.marks(arena, &directives::as_fences(text, &blocks));
    // With other definitions than in `look` there may be other blocks.
    if !directives::are_all_blocks(root, &blocks) {
        root = reader.without_marks(arena, text);
    }
    if has_emoji(text) {
        refuse_emoji(root, text);
    }
    if text.contains(NAME_START) {
        take_names(root, text);
    }
    root
}

/// Nodes that a document may have: for a byte of its text, and besides. Every written cell takes at least a byte, but the
/// parser also adds the missing ones.
const NODES: usize = 2;
const SPARE_NODES: usize = 50_000;

/// The parser with the options of one document.
struct Reader {
    /// `false`: its tables have far more cells than are written, and stay a text.
    tables: Cell<bool>,
}

impl Reader {
    fn read<'a>(&self, arena: &'a Arena<'a>, text: &str, o: &mut Options) -> Node<'a> {
        if self.tables.get() && text.contains('|') {
            let most = arena.len() + text.len() * NODES + SPARE_NODES;
            count_call();
            if let Ok(root) = try_parse_document(arena, text, o, &|| arena.len() > most) {
                return root;
            }
            self.tables.set(false);
        }
        o.extension.table = self.tables.get();
        count_call();
        parse_document(arena, text, o)
    }

    /// Only for the places of blocks: marks in their texts are not read.
    fn look<'a>(&self, arena: &'a Arena<'a>, text: &str) -> Node<'a> {
        let mut o = options();
        blocks_of(text, &mut o);
        let text = if o.extension.description_lists { hide_definitions(text) } else { Cow::Borrowed(text) };
        self.read(arena, &text, &mut o)
    }

    fn marks<'a>(&self, arena: &'a Arena<'a>, text: &str) -> Node<'a> {
        let mut o = options();
        // An ordinary document takes no more time than without them.
        o.extension.highlight = text.contains(HIGHLIGHT);
        o.extension.superscript = text.contains(SUPERSCRIPT);
        // Without it one `~` would strike out.
        o.extension.subscript = text.contains(SUBSCRIPT);
        o.extension.shortcodes = has_emoji(text);
        blocks_of(text, &mut o);
        let root = self.read(arena, text, &mut o);
        let e = &o.extension;
        if !(e.highlight || e.superscript || e.subscript || e.description_lists) || !has_new(root) {
            return root;
        }
        self.by_rules(arena, text, root, &mut o).unwrap_or_else(|| {
            o.extension.highlight = false;
            o.extension.superscript = false;
            o.extension.description_lists = false;
            self.read(arena, text, &mut o)
        })
    }

    /// The text as it is written, parsed once: `==`, `^` and definitions stay a text.
    fn without_marks<'a>(&self, arena: &'a Arena<'a>, text: &str) -> Node<'a> {
        let mut o = options();
        // Without it one `~` would strike out.
        o.extension.subscript = text.contains(SUBSCRIPT);
        o.extension.shortcodes = has_emoji(text);
        blocks_of(text, &mut o);
        o.extension.description_lists = false;
        self.read(arena, text, &mut o)
    }
}

/// Every call of the parser is counted in tests.
fn count_call() {
    #[cfg(test)]
    tests::CALLS.with(|c| c.set(c.get() + 1));
}

/// Blocks that not every document has.
fn blocks_of(text: &str, o: &mut Options) {
    o.extension.description_lists = has_definition(text);
    o.extension.footnotes = has_note(text);
    o.extension.alerts = text.contains("[!");
    o.parse.leave_footnote_definitions = true;
}

/// `~ text` is never a definition.
fn hide_definitions(text: &str) -> Cow<'_, str> {
    let mut out = Cow::Borrowed(text);
    for (at, _) in text.match_indices(SUBSCRIPT) {
        let after = text.as_bytes().get(at + 1);
        if matches!(after, None | Some(b' ' | b'\t' | b'\r' | b'\n')) && !text[..at].ends_with(SUBSCRIPT) {
            out.to_mut().replace_range(at..at + 1, "\u{1}");
        }
    }
    out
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
        let find = |mark, from: &[char]| Some((mark, from.iter().find(|c| absent(c))?.to_string()));
        let all = |range: core::ops::RangeInclusive<char>| range.collect::<Vec<_>>();
        Some(Masks([
            find(HIGHLIGHT, &all(FOR_HIGHLIGHT))?,
            find(SUPERSCRIPT, &[&FOR_SUPERSCRIPT[..], &all(FOR_SUPERSCRIPT_AT_LAST)].concat())?,
            find(SUBSCRIPT, &all(FOR_SUBSCRIPT))?,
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

impl Reader {
    /// `None`: nothing to put in place of the marks.
    fn by_rules<'a>(&self, arena: &'a Arena<'a>, text: &str, first: Node<'a>, o: &mut Options) -> Option<Node<'a>> {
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
            let all = round + 1 >= ROUNDS;
            // Mostly the second time is the last one. If not, trees that are not the last one do not stay in memory.
            if round > 2 {
                wrong = wrong_marks(self.read(&Arena::new(), &masked, o), &masked, &lines, all);
                if !wrong.is_empty() {
                    continue;
                }
            }
            let root = self.read(arena, &masked, o);
            wrong = wrong_marks(root, &masked, &lines, all);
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

/// There may be `:name:` of an emoji.
fn has_emoji(text: &str) -> bool {
    let name =
        |p: &str| !p.is_empty() && p.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'_'));
    let mut parts = text.split(':').skip(1).peekable();
    while let Some(part) = parts.next() {
        if parts.peek().is_some() && name(part) {
            return true;
        }
    }
    false
}

/// `:name:` with a letter or a digit right next to it is a text: `a:b:c`, `10:30:45`. So is one after a `:` that does not
/// close another emoji: `std::b::c`.
fn refuse_emoji(root: Node, text: &str) {
    let lines = line_starts(text);
    // Where the last emoji ends.
    let mut last = 0;
    for n in root.descendants() {
        let mut data = n.data.borrow_mut();
        let NodeValue::ShortCode(s) = &data.value else { continue };
        let r = bytes_at(&lines, data.sourcepos);
        let source = format!(":{}:", s.code);
        let refused = text.get(r.clone()) == Some(&source) && {
            let before = text[..r.start].chars().next_back();
            let after = text[r.end..].chars().next();
            before.is_some_and(is_word) || after.is_some_and(is_word) || before == Some(':') && r.start != last
        };
        if refused {
            data.value = NodeValue::Text(source.into());
        } else {
            last = r.end;
        }
    }
}

/// The text of a node and of all inside it, as `collect_text` of the parser gives it, but with emoji: themselves, or
/// their `:name:` as in the source.
pub fn plain_text(node: Node, names: bool) -> String {
    let mut out = String::new();
    for n in node.descendants() {
        match &n.data.borrow().value {
            NodeValue::Text(t) => out.push_str(t),
            NodeValue::Code(c) => out.push_str(&c.literal),
            NodeValue::SoftBreak | NodeValue::LineBreak => out.push(' '),
            NodeValue::ShortCode(s) if names => out.extend([":", &s.code, ":"]),
            NodeValue::ShortCode(s) => out.push_str(&s.emoji),
            _ => {}
        }
    }
    out
}

/// There may be a definition of a footnote: `[^name]:`. Without one, `[^name]` is a text.
fn has_note(text: &str) -> bool {
    let Some(first) = text.find("[^") else { return false };
    let bytes = &text.as_bytes()[first..];
    let mut open = false;
    bytes.iter().enumerate().any(|(i, b)| {
        match b {
            b'[' if bytes.get(i + 1) == Some(&b'^') => open = true,
            b' ' | b'\t' | b'\r' | b'\n' => open = false,
            b']' => return std::mem::take(&mut open) && bytes.get(i + 1) == Some(&b':'),
            _ => {}
        }
        false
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
            NodeValue::FootnoteReference(f) => with(&mut f.name),
            NodeValue::Alert(a) => a.title.iter_mut().for_each(with),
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
    let bytes = |p: Sourcepos| bytes_at(lines, p);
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

// ---- Names of headings and footnotes -----------------------------------------------------------------------

const NAME_START: &str = "{#";

/// `{#name}` at the end of the text of a heading, after a space: where it is in the document. `None` too when it is all the
/// text, or when a mark is open before it and closed in it: then the reader sees it.
pub fn heading_name(heading: Node, text: &str, lines: &[usize]) -> Option<Range<usize>> {
    let name = written_name(heading, text, lines)?;
    // `parse` has taken it out of the text.
    let last = bytes_at(lines, heading.last_child()?.data.borrow().sourcepos);
    (last.end <= name.start).then_some(name)
}

/// It is found by the source: `comrak` knows only Latin names, and takes `{.a b=c}` out of a heading too.
fn written_name(heading: Node, text: &str, lines: &[usize]) -> Option<Range<usize>> {
    let data = heading.data.borrow();
    let NodeValue::Heading(h) = &data.value else { return None };
    let r = bytes_at(lines, data.sourcepos);
    let source = text.get(r.start..r.end.min(text.len()))?;
    let body = if h.setext { &source[..source.rfind(['\r', '\n'])?] } else { source }.trim_end();
    let body = if h.closed { body.trim_end_matches('#').trim_end() } else { body };
    let start = body.strip_suffix('}')?.rfind('{')?;
    let name = body[start..body.len() - 1].strip_prefix(NAME_START)?;
    let fits = !name.is_empty() && !name.contains(|c: char| c.is_whitespace() || "()[]{}".contains(c));
    (fits && body[..start].ends_with([' ', '\t'])).then_some(r.start + start..r.start + body.len())
}

fn take_names(root: Node, text: &str) {
    let lines = line_starts(text);
    for heading in root.descendants() {
        let Some(name) = written_name(heading, text, &lines) else { continue };
        // The text where it starts. What follows are marks and links that the parser saw in the name.
        let starts_before = |n: &Node| bytes_at(&lines, n.data.borrow().sourcepos).start < name.start;
        let Some(node) = heading.reverse_children().find(starts_before) else { continue };
        let at = node.data.borrow().sourcepos;
        let r = bytes_at(&lines, at);
        let left = match &node.data.borrow().value {
            NodeValue::Text(content) if r.end > name.start => {
                content.rsplit_once(NAME_START).and_then(|(before, _)| {
                    let left = before.trim_end();
                    let shown = !left.is_empty() || node.previous_sibling().is_some();
                    (left.len() < before.len() && shown).then(|| left.to_string())
                })
            }
            _ => None,
        };
        let Some(left) = left else { continue };
        while let Some(next) = node.next_sibling() {
            next.detach();
        }
        if left.is_empty() {
            node.detach();
            continue;
        }
        let mut data = node.data.borrow_mut();
        data.sourcepos.end.line = at.start.line;
        data.sourcepos.end.column = at.start.column - 1 + text[r.start..name.start].trim_end().len();
        data.value = NodeValue::Text(left.into());
    }
}

/// Length of `[^name]:` at the start of a text.
pub fn note_label(text: &str) -> Option<usize> {
    let name = text.strip_prefix("[^")?;
    let end = name.find([']', ' ', '\t', '\r', '\n']).filter(|end| *end > 0)?;
    name[end..].starts_with("]:").then_some(end + 4)
}

/// `[^name]` in one line and without spaces: the parser lets both in.
pub fn is_note(source: &str) -> bool {
    let name = source.strip_prefix("[^").and_then(|s| s.strip_suffix(']'));
    name.is_some_and(|n| !n.is_empty() && !n.contains(char::is_whitespace))
}

/// The address of a footnote, and of the first reference to it.
pub fn note_address(name: &str) -> String {
    format!("#{NOTE}{}", name.replace('%', "%25"))
}

pub fn note_back_address(name: &str) -> String {
    format!("#{NOTE_BACK}{}", name.replace('%', "%25"))
}

/// Names of footnotes are the same without the case, as for the parser: `ß` is `SS` too.
pub fn note_key(name: &str) -> String {
    name.trim().chars().flat_map(char::to_lowercase).flat_map(char::to_uppercase).flat_map(char::to_lowercase).collect()
}

const NOTE: &str = "fn:";
const NOTE_BACK: &str = "fnref:";

/// Nothing but markers of quotes, lists, definitions and footnotes.
pub fn only_markers(mut text: &str) -> bool {
    let marker = |c: char| c.is_ascii_digit() || " \t>-+*.):".contains(c);
    loop {
        text = text.trim_start_matches(marker);
        match note_label(text) {
            Some(n) => text = &text[n..],
            None => return text.is_empty(),
        }
    }
}

// ---- Places in it ------------------------------------------------------------------------------------------

/// Where `#name` leads to: the heading with `{#name}`, the one with this name as on GitHub, a footnote, or the first
/// reference to a footnote.
pub fn heading(text: &str, name: &str) -> Option<u32> {
    let arena = Arena::new();
    let root = parse(&arena, text);
    let map = SourceMap::new(text);
    let mut names = Anchorizer::new();
    let mut found = None;
    let mut like = None; // the same but for the case
    let lower = name.to_lowercase();
    for n in root.descendants() {
        if !matches!(n.data.borrow().value, NodeValue::Heading(_)) {
            continue;
        }
        let at = n.data.borrow().sourcepos;
        let own = heading_name(n, text, &map.lines).map(|r| &text[r.start + NAME_START.len()..r.end - 1]);
        if own == Some(name) {
            return Some(map.range(at).start);
        }
        // Names of emoji stay in the name of a heading, as on GitHub.
        let id = names.anchorize(&plain_text(n, true));
        if found.is_none() && id == name {
            found = Some(at);
        }
        if like.is_none() && (id == lower || own.is_some_and(|own| own.to_lowercase() == lower)) {
            like = Some(at);
        }
    }
    let note = || {
        let (back, wanted) = match lower.strip_prefix(NOTE_BACK) {
            Some(wanted) => (true, wanted),
            None => (false, lower.strip_prefix(NOTE)?),
        };
        let wanted = note_key(wanted);
        root.descendants().map(|n| n.data.borrow()).find_map(|data| {
            let name = match &data.value {
                NodeValue::FootnoteReference(f) if back => &f.name,
                NodeValue::FootnoteDefinition(f) if !back => &f.name,
                _ => return None,
            };
            (note_key(name) == wanted).then_some(data.sourcepos)
        })
    };
    found.or(like).or_else(note).map(|at| map.range(at).start)
}

/// What the character between the brackets of a check box becomes after a click. `line` is the line up to the closing
/// bracket. `None`: this is not a check box, or it is not in the state `done` the reader saw.
pub fn toggled(line: &str, done: bool) -> Option<&'static str> {
    let (before, mark) = line.strip_suffix(']')?.rsplit_once('[')?;
    let was = match mark {
        " " => false,
        "x" | "X" => true,
        _ => return None,
    };
    (only_markers(before) && !before.trim().is_empty() && was == done).then_some(if done { " " } else { "x" })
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
        bytes_at(&self.lines, p)
    }
}

/// `lines`: where every line starts.
fn bytes_at(lines: &[usize], p: Sourcepos) -> Range<usize> {
    let at = |line: usize, column: usize| lines.get(line.max(1) - 1).map_or(usize::MAX, |l| l + column);
    at(p.start.line, p.start.column.max(1) - 1)..at(p.end.line, p.end.column)
}

pub fn line_starts(text: &str) -> Vec<usize> {
    let bytes = text.as_bytes();
    let ends = |i: &usize| bytes[*i] == b'\n' || bytes[*i] == b'\r' && bytes.get(i + 1) != Some(&b'\n');
    core::iter::once(0).chain((0..bytes.len()).filter(ends).map(|i| i + 1)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    thread_local! {
        /// How many times the parser has read a text.
        pub static CALLS: Cell<usize> = const { Cell::new(0) };
    }

    /// Calls of the parser, nodes that stay in memory, and tables.
    fn work(text: &str) -> (usize, usize, usize) {
        CALLS.with(|c| c.set(0));
        let arena = Arena::new();
        let root = parse(&arena, text);
        let tables = root.descendants().filter(|n| matches!(n.data.borrow().value, NodeValue::Table(_))).count();
        (CALLS.with(Cell::get), arena.len(), tables)
    }

    #[test]
    fn work_for_one_document() {
        assert_eq!(work("a").0, 1);
        assert_eq!(work("::: mermaid\nA\n:::\n").0, 2);
        for wrong in ["> ::: mermaid\n> A\n\n:::\n\n", "```\n::: mermaid\nA\n:::\n```\n\n> ::: mermaid\n\n:::\n\n"] {
            for marks in ["", "a==b c==d\n\n", ":tent: a:b:c\n\n", "==a ^b==c^ ~d ==e^ f==g~ ==h\n\n"] {
                for count in [1, 9, 100] {
                    let calls = work(&format!("{marks}{}", wrong.repeat(count))).0;
                    assert!(calls <= 20, "{calls} {count} {wrong:?} {marks:?}");
                }
            }
        }
    }

    #[test]
    fn tables_with_many_missing_cells() {
        let table = |columns: usize, rows: usize| {
            format!("{}\n{}\n{}\n", "a|".repeat(columns), "-|".repeat(columns), "b\n".repeat(rows))
        };
        let (_, nodes, tables) = work(&table(100, 100));
        assert!(tables == 1 && nodes > 10_000);
        // Over the limit the parser is stopped and called again: both calls are counted. Emoji and blocks stay.
        let over = format!("{}\n:tent:\n\n::: mermaid\nA\n:::\n", table(700, 700));
        let arena = Arena::new();
        CALLS.with(|c| c.set(0));
        let root = parse(&arena, &over);
        let has = |want: fn(&NodeValue) -> bool| root.descendants().any(|n| want(&n.data.borrow().value));
        assert!(!has(|v| matches!(v, NodeValue::Table(_))));
        assert!(has(|v| matches!(v, NodeValue::ShortCode(_))));
        assert!(has(|v| matches!(v, NodeValue::CodeBlock(c) if c.fenced && c.closed)));
        assert_eq!(CALLS.with(Cell::get), 3);
        // The document has no tables then.
        let text = table(700, 700);
        let (calls, nodes, tables) = work(&text);
        assert!(calls == 2 && tables == 0 && nodes < 100_000, "{calls} {nodes} {tables}");
        // As many cells that are written.
        let (_, _, tables) =
            work(&format!("{}{}", table(700, 0).trim_end(), format!("\n{}", "b|".repeat(700)).repeat(700)));
        assert_eq!(tables, 1);
    }

    /// Every step of the search for blocks and marks on a document with a table over the limit: its source is seen.
    #[test]
    fn a_table_over_the_limit_with_blocks_around() {
        let table = format!("{}\n{}\n{}", "a|".repeat(716), "-|".repeat(716), "a\n".repeat(716));
        let blocks = "> ::: mermaid\n> A\n\n:::\n\n".repeat(9);
        for marks in ["", "a==b c==d\n\n", ":tent: a==b c==d\n\n"] {
            let text = format!("{table}\n{blocks}{marks}");
            let (calls, nodes, tables) = work(&text);
            assert!(calls <= 20 && nodes < 100_000 && tables == 0, "{calls} {nodes} {tables}");
            let html: String = crate::html::render(&text).into_iter().map(|s| s.html).collect();
            assert!(!html.contains("<table") && html.contains("a|a|"));
            let grid = |d: &crate::decorate::Decoration| format!("{d:?}").contains("Table(");
            assert!(!crate::decorate::decorations(&text).iter().any(grid));
        }
    }

    /// With every character that could stand for `==` in the text, a definition is not one in the end, and the block
    /// seen in it is none.
    #[test]
    fn blocks_that_the_last_parse_does_not_see() {
        let taken: String = FOR_HIGHLIGHT.collect();
        let text = format!("a==b c==d H~2~O {taken}\n\nterm\n\n: ::: mermaid\n  A\n  :::\n");
        let arena = Arena::new();
        let root = parse(&arena, &text);
        let count = |want: fn(&NodeValue) -> bool| root.descendants().filter(|n| want(&n.data.borrow().value)).count();
        assert_eq!(count(|v| matches!(v, NodeValue::CodeBlock(_) | NodeValue::DescriptionList)), 0);
        assert_eq!(count(|v| matches!(v, NodeValue::Highlight | NodeValue::Strikethrough(_))), 0);
        assert_eq!(count(|v| matches!(v, NodeValue::Subscript)), 1);
    }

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

    fn emoji(text: &str) -> Vec<String> {
        sources(text, |v| matches!(v, NodeValue::ShortCode(_)))
    }

    /// `:name:` is an emoji with nothing glued to it.
    #[test]
    fn emoji_by_name() {
        for (text, want) in [
            (":tent:", vec![":tent:"]),
            (":+1: :-1:", vec![":+1:", ":-1:"]),
            (":tent::cat::dog:", vec![":tent:", ":cat:", ":dog:"]),
            (":joy:! (:cat:) «:dog:»", vec![":joy:", ":cat:", ":dog:"]),
            (":cat::dog:x", vec![":cat:"]),
            ("# :tent:\n\n[:cat:](u) **:dog:**", vec![":tent:", ":cat:", ":dog:"]),
            ("|:tent:|a\\|b :cat:|\n|-|-|\n|\\| :dog:|:joy:|", vec![":tent:", ":cat:", ":dog:", ":joy:"]),
            ("> - a\n:cat:\n\n  :dog:", vec![":cat:", ":dog:"]),
            ("a\n   :cat:\n\t:dog:\n===", vec![":cat:", ":dog:"]),
            // Texts.
            ("a:b:c std::b::c 10:30:45 1:100:5 :nope: `:cat:` \\:cat:", vec![]),
            ("a:cat: :cat:b 1:cat: :cat:1 и\u{306}:cat:", vec![]),
            ("::cat: x:cat::dog: :nope::cat:", vec![]),
            ("http://a.b:100:/c:cat: <http://a.b/:cat:> [x](/:cat:) localhost:8080:100:", vec![]),
            ("```\n:cat:\n```\n\n    :cat:\n\n<b a=\":cat:\">", vec![]),
        ] {
            assert_eq!(emoji(text), want, "{text:?}");
            assert_eq!(emoji(&text.replace('\n', "\r\n")), want, "{text:?}");
        }
    }

    /// Emoji do not change the name of a heading.
    #[test]
    fn headings_with_emoji() {
        let text = "[a](#tent-поход)\n\n# :tent: Поход\n\n## :cat: {#кот}\n";
        assert_eq!(heading(text, "tent-поход"), Some(18));
        assert_eq!(heading(text, "кот"), Some(34));
        assert_eq!(heading(text, "поход"), None);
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
                let mask = |c| {
                    FOR_HIGHLIGHT.contains(&c)
                        || FOR_SUBSCRIPT.contains(&c)
                        || FOR_SUPERSCRIPT.contains(&c)
                        || FOR_SUPERSCRIPT_AT_LAST.contains(&c)
                };
                assert!(!s.contains(mask), "{text:?}")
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

    /// A `^` that is a text does not change how the marks of emphasis next to it are read.
    #[test]
    fn carets_next_to_emphasis() {
        let emphasized = |text| sources(text, |v| matches!(v, NodeValue::Emph(_) | NodeValue::Strong(_)));
        for text in ["a*^b*c", "a*^b*c ^d e^", "a**^b**c", "a**^b**c ^d e^", "a*b^*c ^d e^", "a_^b_ ^d e^"] {
            let alone = emphasized(text.split(" ^d").next().unwrap());
            assert_eq!(emphasized(text), alone, "{text}");
        }
        assert_eq!(emphasized("a*^b*c ^d e^"), [""; 0]);
        // The text has some or all of what stands for `^`.
        let all: String = FOR_SUPERSCRIPT.iter().collect();
        for text in ["100%, a*^b*c ^d e^", &format!("{all} ^d e^ x^2^"), "&#37; ^d e^"] {
            let arena = Arena::new();
            let read = parse(&arena, text).first_child().unwrap().collect_text();
            assert!(read.contains("^d e^") && !read.contains("%d"), "{text}: {read}");
        }
    }

    fn notes(text: &str) -> Vec<String> {
        sources(text, |v| matches!(v, NodeValue::FootnoteReference(_)))
    }

    #[test]
    fn footnotes_are_found() {
        for (text, want) in [
            ("a[^1]\n\n[^1]: b", vec!["[^1]"]),
            ("a[^note] [^имя]\n\n[^note]: b\n[^имя]: c", vec!["[^note]", "[^имя]"]),
            ("[^1]: b[^2]\n\n[^2]: c\n\na[^1]", vec!["[^2]", "[^1]"]),
            ("a[^1]\n\n> [^1]: b", vec!["[^1]"]),
            ("|a[^1]|\n|-|\n\n[^1]: b", vec!["[^1]"]),
            // Together with marks that are a text.
            ("a==b[^1] c==d 2^10 [^1] 3^4\n\n[^1]: x^2 y^3", vec!["[^1]", "[^1]"]),
            // Not footnotes.
            ("a[^1] [^2]\n\n[^2]: b", vec!["[^2]"]),
            ("a[^1]", vec![]),
            ("a[^1]\n\n\\[^1]: b", vec![]),
            ("a[^b c]\n\n[^b c]: d", vec![]),
            ("`a[^1]` \\[^1]\n\n[^1]: b", vec![]),
        ] {
            assert_eq!(notes(text), want, "{text:?}");
        }
        let html = "a[^1]\n\n[^1]:";
        assert!(has_note(html) && !has_note("[^a [b]: c") && !has_note("[a]: b [^1]"));
    }

    #[test]
    fn names_of_headings() {
        let name = |text: &str| {
            let arena = Arena::new();
            let root = parse(&arena, text);
            let lines = line_starts(text);
            let heading = root.descendants().find(|n| matches!(n.data.borrow().value, NodeValue::Heading(_))).unwrap();
            let name = heading_name(heading, text, &lines).map(|r| text[r].to_string());
            (heading.collect_text(), name)
        };
        for (text, shown, want) in [
            ("### a {#my-id}", "a", "{#my-id}"),
            ("# Привет {#привет}  ", "Привет", "{#привет}"),
            ("# D {#d} #", "D", "{#d}"),
            ("a {#s}\n===", "a", "{#s}"),
            ("a\nb {#s}\n---", "a b", "{#s}"),
            ("> a {#s}\n> ===", "a", "{#s}"),
            ("# **a** {#b}", "a", "{#b}"),
            ("# &amp; a\t{#b}", "& a", "{#b}"),
            ("# 2^10 a==b 3^4 c==d {#b}", "2^10 a==b 3^4 c==d", "{#b}"),
            // Marks and addresses in a name mean nothing.
            ("# a {#_x_}", "a", "{#_x_}"),
            ("# a {#b*c*}", "a", "{#b*c*}"),
            ("# a {#x^2^==y==}", "a", "{#x^2^==y==}"),
            ("# a {#http://b.c}", "a", "{#http://b.c}"),
            ("# a {#b} {#c}", "a {#b}", "{#c}"),
        ] {
            for eol in ["\n", "\r\n", "\r"] {
                assert_eq!(name(&text.replace('\n', eol)), (shown.into(), Some(want.into())), "{text:?} {eol:?}");
            }
        }
        for (text, shown) in [
            ("## Настройка {a=b}", "Настройка {a=b}"),
            ("# a {.b c=d}", "a {.b c=d}"),
            ("# {#b}", "{#b}"),
            ("# a{#b}", "a{#b}"),
            ("# a {#b} c", "a {#b} c"),
            ("# a {#}", "a {#}"),
            ("# a {# b}", "a {# b}"),
            ("# a {#b(c)}", "a {#b(c)}"),
            ("# a \\{#b}", "a {#b}"),
            ("# a `{#b}`", "a {#b}"),
            ("# *a {#b*}", "a {#b}"),
            ("a\n{#b}\n===", "a {#b}"),
        ] {
            assert_eq!(name(text), (shown.into(), None), "{text:?}");
        }
        let arena = Arena::new();
        assert_eq!(parse(&arena, "a {#b}").collect_text(), "a {#b}");
    }

    #[test]
    fn places_by_name() {
        let text = "# Total\n\nя[^1] [^имя][^1] [^50%]\n\n## A {#total}\n\n## B {#total}\n\nC {#привет}\n===\n\n## D d {#Id} ##\n\n\
                    [^1]: x[^имя]\n[^имя]: y\n[^50%]: z\n\n> [^1]: twice\n";
        let at = |name: &str| {
            let from = heading(text, name)? as usize;
            Some(String::from_utf16_lossy(&text.encode_utf16().skip(from).take(6).collect::<Vec<_>>()))
        };
        for (name, want) in [
            // The own name of a heading is before the usual ones, and the first of the same is taken.
            ("total", "## A {"),
            ("Total", "# Tota"),
            ("a", "## A {"),
            ("привет", "C {#пр"),
            ("Id", "## D d"),
            ("id", "## D d"),
            ("d-d", "## D d"),
            ("fn:1", "[^1]: "),
            ("fnref:1", "[^1] ["),
            ("fn:имя", "[^имя]"),
            ("fnref:имя", "[^имя]"),
            ("fn:50%", "[^50%]"),
            ("fn:ИМЯ", "[^имя]"),
        ] {
            assert_eq!(at(name).as_deref(), Some(want), "{name}");
        }
        assert_ne!(heading(text, "fn:имя"), heading(text, "fnref:имя"));
        for name in ["d", "fn:2", "fnref:", "fn", "d-d-id"] {
            assert_eq!(at(name), None, "{name}");
        }
        assert_eq!(note_address("50%"), "#fn:50%25");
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

    /// Marks that are hidden from the parser come back in a title too.
    #[test]
    fn titles_of_alerts() {
        let titles = |text: &str| {
            let arena = Arena::new();
            let title = |n: Node| match &n.data.borrow().value {
                NodeValue::Alert(a) => Some(a.title.clone()),
                _ => None,
            };
            parse(&arena, text).descendants().filter_map(title).collect::<Vec<_>>()
        };
        assert_eq!(titles("> [!note]\n> a\n\n> [!TIP]  b \n"), [None, Some("b".to_string())]);
        let title = "2^10 a==b and ~/c ==d==";
        assert_eq!(titles(&format!("> [!NOTE] {title}\n> 2^10 a==b and c==d ~/e ~/f\n")), [Some(title.to_string())]);
        assert_eq!(titles("> [!NOPE]\n\n[!NOTE]\n\n    > [!NOTE]\n"), []);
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
        for line in ["[^имя]: - [ ]", "> [^1]: 1. [ ]", "- [^a]: [^b]: * [ ]"] {
            assert_eq!((toggled(line, false), toggled(line, true)), (Some("x"), None), "{line}");
        }
        for line in ["[^a b]: - [ ]", "[^1] - [ ]", "[^]: - [ ]", "[a]: - [ ]"] {
            assert_eq!(toggled(line, false), None, "{line}");
        }
        for line in ["", "]", "[ ]", "  [ ]", "text [ ]", "- a [x]", "- [y]", "- []", "- [ ] ", "- [xx]"] {
            assert_eq!((toggled(line, false), toggled(line, true)), (None, None), "{line}");
        }
    }
}
