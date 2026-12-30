//! Actions of the toolbox: the text and the selection → edits and the new selection. No AppKit and no host here.
//!
//! Lists are commands of the host: here is only whether their buttons are pressed.

use crate::parse::{
    heading_name, highlights, is_note, note_label, only_markers, parse, SourceMap, HIGHLIGHT, SUBSCRIPT, SUPERSCRIPT,
};
use comrak::nodes::{NodeHeading, NodeValue};
use comrak::Arena;
use core::cell::Cell;
use core::ops::Range;
use std::borrow::Cow;
use std::path::{Component, Path};
use std::rc::Rc;
use znotes_plugin::{Edit, Range16};

type Bytes = Range<usize>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Style {
    Bold,
    Italic,
    Strike,
    Highlight,
    Code,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum List {
    Bulleted,
    Numbered,
    Check,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Button {
    Style(Style),
    /// 1 to 6; 0 is plain text.
    Heading(u8),
    Quote,
    CodeBlock,
    Rule,
    /// `Page` knows only its state: the host changes lists.
    List(List),
    /// Links and images need a form: `Page::form`, then `Page::insert`.
    Link,
    Image,
    /// `Page` knows only whether a new one may come here. What it does is in `table`.
    Table,
}

/// Edits of one step of undo, in order and not overlapping, and what is selected after them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Change {
    pub edits: Vec<Edit>,
    pub selection: Vec<Range16>,
}

/// The markup takes too much work to be looked through: nothing is known about it, and nothing changes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TooHard;

/// How many steps one `Page` may make: at least so many, and so many more for every byte of the text. A step is one
/// look at a node or a character that may be looked at again. Steps do not depend on the speed of the machine.
const STEPS: usize = 5_000_000;
const STEPS_PER_BYTE: usize = 40;
/// Steps to go to the node around: they are far from each other in memory.
const STEPS_UP: usize = 8;
/// How many times the ranges that lose a style may grow. Random texts need up to four.
const ROUNDS: usize = 8;

/// Columns and rows without the header.
const NEW_TABLE: [usize; 2] = [3, 2];

/// What the window of a link or an image starts with. For a table: the numbers of columns and rows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Form {
    /// The text of the link or the description of the image, as Markdown.
    pub text: String,
    pub url: String,
    /// The window changes what is already in the document.
    pub existing: bool,
    /// "Remove link" is possible. A bare address is a link by itself.
    pub removable: bool,
}

/// The address for a chosen file: from the folder of the document, or the full path while there is no folder.
pub fn address(file: &Path, folder: Option<&Path>) -> String {
    let parts = |p: &Path| -> Vec<String> {
        let named = |c| matches!(c, Component::Normal(_) | Component::ParentDir);
        p.components().filter(|c| named(*c)).map(|c| encode(&c.as_os_str().to_string_lossy())).collect()
    };
    let file = parts(file);
    let Some(folder) = folder.map(parts) else {
        return format!("/{}", file.join("/"));
    };
    let same = file.iter().zip(&folder).take_while(|(a, b)| a == b).count();
    let mut path = vec!["..".to_string(); folder.len() - same];
    path.extend_from_slice(&file[same..]);
    // `10:30.txt` would be read as a scheme.
    let scheme = path.first().is_some_and(|p| p.contains(':'));
    (if scheme { "./" } else { "" }).to_string() + &path.join("/")
}

/// Characters of a file name that mean something else in an address or in Markdown.
fn encode(name: &str) -> String {
    let special = |c: char| c.is_ascii_control() || " %#?()<>[]\\\"`|*&".contains(c);
    name.chars().map(|c| if special(c) { format!("%{:02X}", c as u32) } else { c.to_string() }).collect()
}

/// An address in the parentheses of a link, so that it is read back as it was typed.
fn destination(url: &str) -> String {
    let nested = balanced(url, '(', ')', &[]);
    let last = url.rfind(';').unwrap_or(0);
    let mut out = String::new();
    for (i, c) in url.char_indices() {
        match c {
            '(' | ')' if !nested => out.extend(['\\', c]),
            '\\' => out.push_str("\\\\"),
            // `&copy;` would become ©.
            '&' if i < last => out.push_str("&amp;"),
            '<' | '>' | '`' => out.push_str(&format!("%{:02X}", c as u32)),
            c if c.is_whitespace() || c.is_control() => {
                c.encode_utf8(&mut [0; 4]).bytes().for_each(|b| out.push_str(&format!("%{b:02X}")));
            }
            c => out.push(c),
        }
    }
    out
}

/// The text between the brackets of a link.
fn label(text: &str) -> String {
    let text = text.trim().replace("\r\n", " ").replace(['\n', '\r'], " ");
    let mut out = String::new();
    let code = code_in(&text);
    if balanced(&text, '[', ']', &code) {
        out.push_str(&text);
    } else {
        for (i, c) in text.char_indices() {
            if matches!(c, '[' | ']') && !escaped(&text, i) && !in_ranges(&code, i) {
                out.push('\\');
            }
            out.push(c);
        }
    }
    if escaped(&out, out.len()) {
        out.push('\\');
    }
    out
}

/// The parser takes no longer runs of backticks for marks of code.
const MAX_TICKS: usize = 80;

/// Pieces of code in the text of a link: brackets there are plain characters, and so are backslashes.
fn code_in(text: &str) -> Vec<Bytes> {
    let ticks = |at: usize| text.as_bytes()[at..].iter().take_while(|b| **b == b'`').count();
    let (mut out, mut at) = (Vec::new(), 0);
    // Lengths with no such run up to the end: there is none for the next ones either.
    let mut alone = [false; MAX_TICKS + 1];
    while let Some(next) = text[at..].find('`') {
        let start = at + next;
        if escaped(&text[at..], next) {
            at = start + 1;
            continue;
        }
        let n = ticks(start);
        let mut end = start + n;
        if n > MAX_TICKS || alone[n] {
            at = end;
            continue;
        }
        // Up to the next run of the same length.
        at = loop {
            let Some(next) = text[end..].find('`') else {
                alone[n] = true;
                break start + n;
            };
            let run = ticks(end + next);
            end += next + run;
            if run == n {
                out.push(start..end);
                break end;
            }
        };
    }
    out
}

/// `ranges`: in order.
fn in_ranges(ranges: &[Bytes], at: usize) -> bool {
    ranges.get(ranges.partition_point(|r| r.end <= at)).is_some_and(|r| r.start <= at)
}

/// `code`: where the characters do not count.
fn balanced(text: &str, open: char, close: char, code: &[Bytes]) -> bool {
    let mut depth = 0i32;
    for (i, c) in text.char_indices().filter(|c| c.1 == open || c.1 == close) {
        if !escaped(text, i) && !in_ranges(code, i) {
            depth += if c == open { 1 } else { -1 };
        }
        // The parser reads up to 32 nested parentheses.
        if !(0..=30).contains(&depth) {
            return false;
        }
    }
    depth == 0
}

/// An odd number of backslashes before `at`.
fn escaped(text: &str, at: usize) -> bool {
    text.as_bytes()[..at].iter().rev().take_while(|b| **b == b'\\').count() % 2 == 1
}

fn escape_pipes(text: &str) -> String {
    let mut out = String::new();
    for (i, c) in text.char_indices() {
        if c == '|' && !escaped(text, i) {
            out.push('\\');
        }
        out.push(c);
    }
    out
}

/// The same characters that ⌘D of the editor takes for a word.
fn in_word(c: char) -> bool {
    c == '_' || c.is_alphanumeric() || ('\u{300}'..='\u{36f}').contains(&c)
}

fn overlap(a: &Bytes, b: &Bytes) -> bool {
    a.start < b.end && b.start < a.end
}

fn contains(a: &Bytes, b: &Bytes) -> bool {
    a.start <= b.start && b.end <= a.end
}

fn strictly(r: &Bytes, at: usize) -> bool {
    r.start < at && at < r.end
}

/// The longest run of backticks.
fn backticks(text: &str) -> usize {
    text.split(|c| c != '`').map(str::len).max().unwrap_or(0)
}

/// Columns of a line up to `text.len()`: a tab goes to the next multiple of four.
fn columns(text: &str) -> usize {
    text.chars().fold(0, next_column)
}

fn next_column(n: usize, c: char) -> usize {
    if c == '\t' {
        n + 4 - n % 4
    } else {
        n + 1
    }
}

/// Length of the longest start of `text` that takes no more than `width` columns.
fn within(text: &str, width: usize) -> usize {
    let mut n = 0;
    let wide = |c| {
        n = next_column(n, c);
        n > width
    };
    text.find(wide).unwrap_or(text.len())
}

/// Length of a list marker at the start of `text`, without the space after it.
fn marker(text: &str) -> Option<usize> {
    let digits = text.bytes().take_while(u8::is_ascii_digit).count();
    let mark = text.as_bytes().get(digits)?;
    let fits = if digits == 0 { b"-+*".contains(mark) } else { b".)".contains(mark) };
    (fits && matches!(text.as_bytes().get(digits + 1), None | Some(b' ' | b'\t'))).then_some(digits + 1)
}

/// The same for the `:` of a definition.
fn definition(text: &str) -> Option<usize> {
    (text.strip_prefix(':')?.is_empty() || text[1..].starts_with([' ', '\t'])).then_some(1)
}

/// Columns that the lines below a footnote start with, whatever its name is.
const NOTE_INDENT: usize = 4;

/// What a line starts with, for the next lines of a footnote: spaces instead of its name.
fn below_note(start: &str) -> Cow<'_, str> {
    let mut out = Cow::Borrowed(start);
    while let Some((at, n)) = out.match_indices("[^").find_map(|(at, _)| Some((at, note_label(&out[at..])?))) {
        let rest = out[at + n..].trim_start_matches([' ', '\t']);
        out = Cow::Owned(format!("{}{}{rest}", &out[..at], " ".repeat(NOTE_INDENT)));
    }
    out
}

/// Where a backslash goes in the text of a heading that loses its `#`, if the text would be read as a list, a quote or
/// another block. `item`: a list marker stands before it. `after`: a line with text is above it.
fn block_start(text: &str, item: bool, after: bool) -> Option<usize> {
    if text.is_empty() {
        return None;
    }
    let task = ["[ ]", "[x]", "[X]"].iter().find_map(|t| text.strip_prefix(t));
    if item && task.is_some_and(|rest| rest.is_empty() || rest.starts_with([' ', '\t'])) {
        return Some(0);
    }
    // The line above may be read as its term.
    if definition(text).is_some() {
        return Some(0);
    }
    // The line of a heading with `===` or `---`.
    if after && ["=", "-"].iter().any(|c| text.trim_start_matches(c).is_empty()) {
        return Some(0);
    }
    let arena = Arena::new();
    let Some(first) = parse(&arena, text).first_child() else {
        // A definition of a link.
        return Some(0);
    };
    let value = &first.data.borrow().value;
    match value {
        // `1\.`: a backslash before a digit would stay in the text.
        NodeValue::List(_) => Some(text.bytes().take_while(u8::is_ascii_digit).count()),
        NodeValue::Paragraph | NodeValue::HtmlBlock(_) => None,
        _ => Some(0),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum SpanKind {
    Style(Style),
    /// `url`, `title`, and whether the source has only the address.
    Link(String, String, bool),
    Image(String, String),
    /// `^` or `~`: no button makes them, and none may break them.
    Script(&'static str),
    /// `[^name]`.
    Note,
    /// `:name:`, one sign for the reader.
    Emoji,
    Html,
}

/// An inline node: `outer` with its marks, `inner` without them.
#[derive(Debug)]
struct Span {
    kind: SpanKind,
    outer: Bytes,
    inner: Bytes,
    /// The nearest node of the block that starts earlier and does not end before this one: with its own parents, all
    /// the nodes around.
    parent: Option<usize>,
}

impl Span {
    fn is(&self, style: Style) -> bool {
        self.kind == SpanKind::Style(style)
    }

    /// Nothing can be formatted inside.
    fn atom(&self) -> bool {
        let open = [Style::Bold, Style::Italic, Style::Strike, Style::Highlight].iter().any(|s| self.is(*s));
        !(open || matches!(self.kind, SpanKind::Link(_, _, false) | SpanKind::Script(_)))
    }

    fn marks(&self) -> [Bytes; 2] {
        [self.outer.start..self.inner.start, self.inner.end..self.outer.end]
    }

    fn crosses(&self, r: &Bytes) -> bool {
        overlap(&self.outer, r) && !contains(r, &self.outer) && !contains(&self.inner, r)
    }
}

#[derive(Debug)]
enum BlockKind {
    /// A paragraph or a heading.
    Text(Option<NodeHeading>),
    /// Cells: line and range.
    Table(Vec<(usize, Bytes)>),
    Rule,
    Code {
        fenced: bool,
        closed: bool,
        offset: usize,
    },
    Html,
    /// The first line of an alert: `[!NOTE]`, maybe with a title. Its text is not Markdown.
    Alert,
    /// The YAML block at the top of the file.
    Front,
}

/// A block without other blocks inside.
#[derive(Debug)]
struct Block {
    kind: BlockKind,
    first: usize,
    last: usize,
    start: usize,
    spans: Vec<Span>,
    /// `{#name}` of a heading.
    name: Option<Bytes>,
    /// The next lines are its definitions.
    term: bool,
}

impl Block {
    fn setext(&self) -> bool {
        matches!(self.kind, BlockKind::Text(Some(ref h)) if h.setext)
    }

    fn code(&self) -> bool {
        matches!(self.kind, BlockKind::Code { .. })
    }

    /// Actions with blocks have nothing to do inside.
    fn closed_to_blocks(&self) -> bool {
        matches!(self.kind, BlockKind::Code { .. } | BlockKind::Table(_) | BlockKind::Front)
    }

    /// `===` under a heading.
    fn underline(&self, line: usize) -> bool {
        self.setext() && line == self.last
    }
}

#[derive(Debug, Default, Clone)]
struct Line {
    /// Without the line break.
    text: Bytes,
    block: Option<usize>,
    quotes: usize,
    /// List items, definitions and footnotes that start here.
    items: usize,
    task: bool,
}

/// What stands in a line before its text.
#[derive(Debug, Default)]
struct Prefix {
    /// The first `>` with the space after it.
    quote: Option<Bytes>,
    /// Nothing but spaces before that `>`.
    leading: bool,
    /// After the last `>`.
    tail: usize,
    /// The same, but also after the last `[^name]:`: a heading takes the place of the markers after it, not of a footnote.
    free: usize,
    /// There is a marker of a list or a definition there.
    marker: bool,
    /// The last marker is `:`.
    definition: bool,
    /// `#` of a heading start here.
    hashes: usize,
    content: usize,
}

/// Where an inserted text leaves a position that is exactly there.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Side {
    /// The position stays before the text. Only the start of a selection goes after it.
    Close,
    /// The position goes after the text. Only the end of a selection stays before it.
    Open,
    /// A cursor goes inside, this far.
    Pair(usize),
}

#[derive(Debug, Default, Clone)]
struct Ops {
    deleted: Vec<Bytes>,
    inserted: Vec<(usize, Side, String)>,
}

impl Ops {
    fn delete(&mut self, r: Bytes) {
        if !r.is_empty() {
            self.deleted.push(r);
        }
    }

    fn insert(&mut self, at: usize, side: Side, text: impl Into<String>) {
        self.inserted.push((at, side, text.into()));
    }

    fn sort(&mut self) {
        self.deleted.sort_by_key(|d| d.start);
        // Two cursors may be between the same marks.
        self.deleted.dedup_by(|next, last| {
            let same = next.start < last.end;
            if same {
                last.end = last.end.max(next.end);
            }
            same
        });
        self.inserted.sort_by_key(|i| (i.0, i.1));
    }

    /// Where a position of the old text goes. Sorts the edits once: there may be thousands of them and of positions.
    fn map(&mut self) -> impl Fn(usize, Option<Side>) -> usize + '_ {
        self.sort();
        let sums = |lengths: &mut dyn Iterator<Item = usize>| -> Vec<usize> {
            let mut out = vec![0];
            lengths.for_each(|n| out.push(out[out.len() - 1] + n));
            out
        };
        let gone = sums(&mut self.deleted.iter().map(|d| d.len()));
        let new = sums(&mut self.inserted.iter().map(|i| i.2.len()));
        move |at, bias| {
            let whole = self.deleted.partition_point(|d| d.end <= at);
            let gone = gone[whole] + self.deleted.get(whole).map_or(0, |d| at.saturating_sub(d.start));
            let before = self.inserted.partition_point(|i| i.0 < at);
            let here =
                self.inserted[before..].iter().take_while(|i| i.0 == at).map(|(_, side, text)| match (side, bias) {
                    (_, Some(Side::Close)) => 0,
                    (_, Some(_)) | (Side::Open, None) => text.len(),
                    (Side::Pair(inside), None) => *inside,
                    (Side::Close, None) => 0,
                });
            at - gone + new[before] + here.sum::<usize>()
        }
    }

    /// Where the marks of highlights will be in the new text: of `old` ones those that stay, and the new ones.
    fn highlights(&mut self, old: Vec<usize>) -> Vec<usize> {
        self.sort();
        let gone = |at: &usize| {
            let next = self.deleted.partition_point(|d| d.end <= *at);
            self.deleted.get(next).is_some_and(|d| d.start <= *at)
        };
        let stay: Vec<usize> = old.into_iter().filter(|at| !gone(at)).collect();
        let new: Vec<(usize, usize)> = (self.inserted.iter().enumerate())
            // An empty pair is not a highlight yet.
            .filter(|(_, (_, side, text))| !matches!(side, Side::Pair(_)) && text.contains(HIGHLIGHT))
            .map(|(i, (at, ..))| (i, *at))
            .collect();
        let lengths: Vec<usize> = self.inserted.iter().map(|i| i.2.len()).collect();
        let first: Vec<usize> = new.iter().map(|n| self.inserted.partition_point(|i| i.0 < n.1)).collect();
        let map = self.map();
        let mut out: Vec<usize> = stay.into_iter().map(|at| map(at, Some(Side::Open))).collect();
        // After what else is inserted there before it.
        let place = |((i, at), first): (&(usize, usize), usize)| {
            map(*at, Some(Side::Close)) + lengths[first..*i].iter().sum::<usize>()
        };
        out.extend(new.iter().zip(first).map(place));
        out.sort_unstable();
        out
    }

    /// `selection`: in the old text.
    fn finish(mut self, page: &Page, selection: &[Bytes]) -> Option<Change> {
        let map = self.map();
        let selection = selection.iter().map(|s| {
            if s.is_empty() {
                let at = map(s.start, None);
                return at..at;
            }
            let start = map(s.start, Some(Side::Open));
            start..map(s.end, Some(Side::Close)).max(start)
        });
        let selection: Vec<Bytes> = selection.collect();
        drop(map);
        self.finish_with(page, selection)
    }

    /// `selection`: in the new text.
    fn finish_with(mut self, page: &Page, selection: Vec<Bytes>) -> Option<Change> {
        self.sort();
        let mut edits: Vec<(Bytes, String)> = Vec::new();
        let mut deleted = self.deleted.iter().cloned().peekable();
        let mut inserted = self.inserted.iter().peekable();
        loop {
            let from = deleted.peek().map(|d| d.start);
            let (range, text) = match inserted.next_if(|i| from.is_none_or(|f| i.0 <= f)) {
                Some(i) => (i.0..i.0, i.2.as_str()),
                None => match deleted.next() {
                    Some(d) => (d, ""),
                    None => break,
                },
            };
            match edits.last_mut() {
                Some(last) if range.start <= last.0.end => {
                    last.0.end = last.0.end.max(range.end);
                    last.1.push_str(text);
                }
                _ => edits.push((range, text.to_string())),
            }
        }
        edits.retain(|e| page.text[e.0.clone()] != e.1);
        if edits.is_empty() {
            return None;
        }
        // Positions of the new text, which nobody has yet: count UTF-16 units over the old text and the edits.
        // Where every edit starts in the new text, in bytes and in units.
        let mut starts: Vec<(usize, u32)> = Vec::with_capacity(edits.len());
        let (mut old, mut new, mut units) = (0, 0, 0);
        for (range, text) in &edits {
            new += range.start - old;
            units += page.utf16(range.start) - page.utf16(old);
            starts.push((new, units));
            old = range.end;
            new += text.len();
            units += znotes_plugin::utf16_len(text);
        }
        let to_utf16 = |at: usize| {
            let Some(last) = starts.partition_point(|s| s.0 < at).checked_sub(1) else {
                return page.utf16(at);
            };
            let ((start, units), (range, text)) = (starts[last], &edits[last]);
            match (at - start).checked_sub(text.len()) {
                Some(rest) => {
                    units + znotes_plugin::utf16_len(text) + page.utf16(range.end + rest) - page.utf16(range.end)
                }
                None => units + znotes_plugin::utf16_len(&text[..at - start]),
            }
        };
        let units = |s: &Bytes| Range16::new(to_utf16(s.start), to_utf16(s.end) - to_utf16(s.start));
        let selection = selection.iter().map(units).collect();
        let edits = edits.into_iter().map(|(r, text)| Edit::new(page.map.index.range16(r), text)).collect();
        Some(Change { edits, selection })
    }
}

/// What a style does with one cursor or one piece of the selected text.
#[derive(Debug)]
enum Target {
    /// The marks around it are not a node for the parser: there is nothing between them, or it does not see them.
    Pair([Bytes; 2]),
    On(Bytes),
    Off(Bytes),
    /// A cursor without a word.
    Empty(usize),
}

/// Where a link or an image goes: into a block, over its span or over a range.
struct Spot<'p> {
    block: Option<usize>,
    span: Option<&'p Span>,
    range: Bytes,
    /// The cursor or the selected text.
    selected: Bytes,
}

/// A parsed document with its selection: which buttons are pressed and available, and what they do.
pub struct Page<'a> {
    text: &'a str,
    map: SourceMap,
    lines: Vec<Line>,
    blocks: Vec<Block>,
    /// List items, definitions and footnotes: the first and the last line, and where the marker is.
    items: Vec<(usize, usize, usize)>,
    /// Blocks of the document itself: the first and the last line, and whether a line after them would still be inside.
    tops: Vec<(usize, usize, bool)>,
    selection: Vec<Bytes>,
    /// Steps that may still be made, also by the pages of changed texts. At 0 whatever was found is not true: see `done`.
    left: Rc<Cell<usize>>,
    /// How many nodes were looked at.
    #[cfg(test)]
    looked: Cell<usize>,
}

impl<'a> Page<'a> {
    pub fn new(text: &'a str, selection: &[Range16]) -> Page<'a> {
        Page::with_steps(text, selection, Rc::new(Cell::new(STEPS + STEPS_PER_BYTE * text.len())))
    }

    fn with_steps(text: &'a str, selection: &[Range16], left: Rc<Cell<usize>>) -> Page<'a> {
        let map = SourceMap::new(text);
        let ends = map.lines.iter().skip(1).copied().chain([text.len()]);
        let lines = map.lines.iter().zip(ends).enumerate().map(|(i, (&start, end))| {
            let line = &text[start..end];
            let body = if i + 1 < map.lines.len() { line.trim_end_matches(['\r', '\n']) } else { line };
            Line { text: start..start + body.len(), ..Line::default() }
        });
        let lines = lines.collect();
        // Inside a line break is the end of its line.
        let place = |at: u32| {
            let at = map.index.to_utf8(at);
            at - usize::from(text[..at].ends_with('\r') && text[at..].starts_with('\n'))
        };
        let bytes = |r: &Range16| place(r.start)..place(r.end());
        let selection = selection.iter().map(bytes).collect();
        let mut page = Page {
            text,
            map,
            lines,
            blocks: Vec::new(),
            items: Vec::new(),
            tops: Vec::new(),
            selection,
            left,
            #[cfg(test)]
            looked: Default::default(),
        };
        page.parse();
        page
    }

    fn parse(&mut self) {
        let arena = Arena::new();
        let root = parse(&arena, self.text);
        let count = self.lines.len();
        // How many quotes start and end at every line: nested ones may be many.
        let mut quotes = vec![0isize; count + 1];
        for n in root.descendants().skip(1) {
            let data = n.data.borrow();
            let at = data.sourcepos;
            let first = (at.start.line.max(1) - 1).min(count - 1);
            let mut last = (at.end.line.max(1) - 1).clamp(first, count - 1);
            let bytes = self.map.bytes(at);
            let bytes = bytes.start.min(self.text.len())..bytes.end.min(self.text.len());
            if n.parent().is_some_and(|p| p.same_node(root)) {
                let open = matches!(&data.value, NodeValue::CodeBlock(c) if c.fenced && !c.closed);
                self.tops.push((first, last, open));
            }
            let kind = match &data.value {
                NodeValue::BlockQuote => {
                    quotes[first] += 1;
                    quotes[last + 1] -= 1;
                    continue;
                }
                NodeValue::Alert(_) => {
                    quotes[first] += 1;
                    quotes[last + 1] -= 1;
                    last = first;
                    BlockKind::Alert
                }
                NodeValue::Item(_)
                | NodeValue::TaskItem(_)
                | NodeValue::DescriptionDetails
                | NodeValue::FootnoteDefinition(_) => {
                    self.lines[first].items += 1;
                    self.lines[first].task |= matches!(data.value, NodeValue::TaskItem(_));
                    self.items.push((first, last, bytes.start));
                    continue;
                }
                NodeValue::TableCell => {
                    if let Some(Block { kind: BlockKind::Table(cells), .. }) = self.blocks.last_mut() {
                        cells.push((first, bytes));
                    }
                    continue;
                }
                NodeValue::Paragraph => BlockKind::Text(None),
                NodeValue::Heading(h) => BlockKind::Text(Some(h.clone())),
                NodeValue::Table(_) => BlockKind::Table(Vec::new()),
                NodeValue::ThematicBreak(_) => BlockKind::Rule,
                NodeValue::CodeBlock(c) => {
                    BlockKind::Code { fenced: c.fenced, closed: c.closed, offset: c.fence_offset }
                }
                NodeValue::HtmlBlock(_) => BlockKind::Html,
                NodeValue::FrontMatter(_) => BlockKind::Front,
                value => {
                    let end = n.last_child().map(|c| self.map.bytes(c.data.borrow().sourcepos).end);
                    if let (Some(mut span), Some(block)) = (self.span(value, bytes, end), self.blocks.last_mut()) {
                        let ended = |i: &usize| block.spans[*i].outer.end <= span.outer.start;
                        span.parent = block.spans.len().checked_sub(1);
                        while let Some(i) = span.parent.filter(ended) {
                            span.parent = block.spans[i].parent;
                        }
                        block.spans.push(span);
                    }
                    continue;
                }
            };
            for line in &mut self.lines[first..=last] {
                line.block = Some(self.blocks.len());
            }
            let term = n.parent().is_some_and(|p| matches!(p.data.borrow().value, NodeValue::DescriptionTerm));
            let name = heading_name(n, self.text, &self.map.lines);
            self.blocks.push(Block { kind, first, last, start: bytes.start, spans: Vec::new(), name, term });
        }
        let mut depth = 0;
        for (line, change) in self.lines.iter_mut().zip(quotes) {
            depth += change;
            line.quotes = depth as usize;
        }
    }

    /// `end`: of the last child. `None`: not a node with marks, or its marks are not where they should be.
    fn span(&self, value: &NodeValue, outer: Bytes, end: Option<usize>) -> Option<Span> {
        let source = self.text.get(outer.clone())?;
        let around = |n: usize| outer.start + n..outer.end.saturating_sub(n).max(outer.start + n);
        let framed = |marks: &[&str]| {
            let mark = marks.iter().find(|m| source.len() >= 2 * m.len() && source.starts_with(**m))?;
            source.ends_with(mark).then(|| around(mark.len()))
        };
        // From the bracket to the one after the last child.
        let bracketed = |open: &str| {
            let start = outer.start + open.len();
            let end = end.unwrap_or(start).max(start);
            let close = self.text.get(end..outer.end)?;
            let close = end + close.len() - close.trim_start().len();
            (source.starts_with(open) && self.text[close..].starts_with(']')).then_some(start..close)
        };
        let whole = outer.start..outer.start;
        let (kind, inner) = match value {
            NodeValue::Strong(_) => (SpanKind::Style(Style::Bold), framed(&["**", "__"])?),
            NodeValue::Emph(_) => (SpanKind::Style(Style::Italic), framed(&["*", "_"])?),
            NodeValue::Strikethrough(_) => (SpanKind::Style(Style::Strike), framed(&["~~"])?),
            NodeValue::Highlight => (SpanKind::Style(Style::Highlight), framed(&[HIGHLIGHT])?),
            NodeValue::Superscript => (SpanKind::Script(SUPERSCRIPT), framed(&[SUPERSCRIPT])?),
            NodeValue::Subscript => (SpanKind::Script(SUBSCRIPT), framed(&[SUBSCRIPT])?),
            NodeValue::Code(c) => {
                let mut inner = framed(&[&"`".repeat(c.num_backticks)])?;
                // One space on both sides belongs to the marks.
                let text = &self.text[inner.clone()];
                if text.len() > 2 && text.starts_with(' ') && text.ends_with(' ') && !text.trim().is_empty() {
                    inner = inner.start + 1..inner.end - 1;
                }
                (SpanKind::Style(Style::Code), inner)
            }
            NodeValue::Link(l) => match bracketed("[") {
                Some(inner) => (SpanKind::Link(l.url.clone(), l.title.clone(), false), inner),
                None => {
                    let inner = if source.starts_with('<') { around(1) } else { outer.clone() };
                    (SpanKind::Link(l.url.clone(), String::new(), true), inner)
                }
            },
            NodeValue::Image(l) => (SpanKind::Image(l.url.clone(), l.title.clone()), bracketed("![")?),
            NodeValue::FootnoteReference(_) if is_note(source) => (SpanKind::Note, whole),
            NodeValue::HtmlInline(_) => (SpanKind::Html, whole),
            // All of it is its text: it has no marks.
            NodeValue::ShortCode(s) if source.strip_prefix(':').and_then(|t| t.strip_suffix(':')) == Some(&s.code) => {
                (SpanKind::Emoji, outer.clone())
            }
            _ => return None,
        };
        Some(Span { kind, outer, inner, parent: None })
    }

    // ---- What the toolbox asks -----------------------------------------------------------------------------

    /// FR-W12: the whole selection is already like this.
    pub fn pressed(&self, button: Button) -> bool {
        match button {
            Button::Style(_) | Button::Link | Button::Image => self.state(button).0,
            Button::Heading(level) => {
                let lines = self.heading_lines();
                !lines.is_empty() && lines.iter().all(|l| self.level(*l) == level)
            }
            Button::Quote => {
                let mut lines = self.touched().filter(|l| !self.blank(*l) && !self.front(*l)).peekable();
                lines.peek().is_some() && self.blocks_allowed() && {
                    let mut first = None;
                    lines.all(|l| self.quoted(l, &mut first))
                }
            }
            Button::CodeBlock => self.all_in(Block::code),
            Button::Rule | Button::Table => false,
            // Pressed when the command of the host would remove the markers.
            Button::List(list) => {
                let mut lines = self.touched().filter(|l| !self.blank(*l)).peekable();
                lines.peek().is_some() && lines.all(|l| self.list(l) == Some(list))
            }
        }
    }

    /// FR-W16.
    pub fn enabled(&self, button: Button) -> bool {
        match button {
            Button::Style(_) | Button::Link | Button::Image => self.state(button).1,
            Button::Heading(_) => !self.heading_lines().is_empty(),
            Button::Quote | Button::List(_) => self.blocks_allowed(),
            Button::CodeBlock => self.all_in(Block::code) || self.blocks_allowed(),
            Button::Rule => self.blocks_allowed() && self.rule_line().is_some(),
            Button::Table => {
                self.selection.len() == 1 && !self.touched().any(|l| self.block(l).is_some_and(Block::closed_to_blocks))
            }
        }
    }

    /// Pressed and enabled: together they take as long as one of them.
    pub fn state(&self, button: Button) -> (bool, bool) {
        match button {
            Button::Style(style) => {
                let targets = self.targets(style);
                let on = targets.iter().all(|t| matches!(t.1, Target::On(_) | Target::Pair(_)));
                (on && !targets.is_empty(), !targets.is_empty())
            }
            Button::Link | Button::Image => {
                let spot = self.spot(button);
                (spot.as_ref().is_some_and(|s| s.span.is_some()), spot.is_some())
            }
            _ => (self.pressed(button), self.enabled(button)),
        }
    }

    /// The selection is in a table, which may be shown as a grid or not.
    pub fn in_grid(&self) -> bool {
        self.all_in(|b| matches!(b.kind, BlockKind::Table(_)))
    }

    /// `None`: nothing to change. Links and images go through `insert`, lists through the host.
    pub fn press(&self, button: Button) -> Result<Option<Change>, TooHard> {
        if !self.enabled(button) {
            return self.done(None);
        }
        let change = match button {
            Button::Style(style) => self.style(style)?,
            Button::Heading(level) => self.heading(if self.pressed(button) { 0 } else { level }),
            Button::Quote => self.quote(),
            Button::CodeBlock if self.pressed(button) => self.remove_fences(),
            Button::CodeBlock => self.add_fences(),
            Button::Rule => self.rule(),
            Button::List(_) | Button::Link | Button::Image | Button::Table => None,
        };
        self.done(change)
    }

    // ---- The limit of work ---------------------------------------------------------------------------------

    /// Counts work that may grow faster than the text. `false`: there was too much of it, and it is time to stop.
    fn spend(&self, steps: usize) -> bool {
        self.left.set(self.left.get().saturating_sub(steps + 1));
        !self.is_over()
    }

    fn is_over(&self) -> bool {
        self.left.get() == 0
    }

    /// The only way out for what was found: an answer after the limit is made of a part of the text.
    pub fn done<T>(&self, found: T) -> Result<T, TooHard> {
        if self.is_over() {
            Err(TooHard)
        } else {
            Ok(found)
        }
    }

    // ---- Lines ---------------------------------------------------------------------------------------------

    fn utf16(&self, at: usize) -> u32 {
        self.map.index.to_utf16(at)
    }

    fn source(&self, line: usize) -> &'a str {
        &self.text[self.lines[line].text.clone()]
    }

    /// Where the text of a line starts for the parser: it skips one U+FEFF at the start of the text, which is not a
    /// column and has to stay the first character.
    fn start(&self, line: usize) -> usize {
        let skipped = line == 0 && self.text.starts_with('\u{feff}');
        self.lines[line].text.start + if skipped { '\u{feff}'.len_utf8() } else { 0 }
    }

    fn blank(&self, line: usize) -> bool {
        self.source(line).trim().is_empty()
    }

    fn line_at(&self, at: usize) -> usize {
        self.map.lines.partition_point(|l| *l <= at) - 1
    }

    fn block(&self, line: usize) -> Option<&Block> {
        self.lines[line].block.map(|b| &self.blocks[b])
    }

    /// The line break to insert next to a line.
    fn newline(&self, line: usize) -> &'a str {
        let after =
            |l: usize| &self.text[self.lines[l].text.end..*self.map.lines.get(l + 1).unwrap_or(&self.text.len())];
        [line, line.saturating_sub(1)].into_iter().map(after).find(|b| !b.is_empty()).unwrap_or("\n")
    }

    /// Lines of a selection. A selection that ends at the start of a line does not touch it.
    fn span_lines(&self, r: &Bytes) -> (usize, usize) {
        let (first, last) = (self.line_at(r.start), self.line_at(r.end));
        (first, if last > first && r.end == self.lines[last].text.start { last - 1 } else { last })
    }

    fn touched(&self) -> impl Iterator<Item = usize> + '_ {
        self.selection.iter().flat_map(|s| {
            let (first, last) = self.span_lines(s);
            first..=last
        })
    }

    /// A line of the YAML block. Actions with blocks leave it alone.
    fn front(&self, line: usize) -> bool {
        self.block(line).is_some_and(|b| matches!(b.kind, BlockKind::Front))
    }

    /// All the lines with text are in such blocks; without such lines, all the empty ones. The YAML block counts only
    /// when no other line with text is selected: `groups` has nothing to do then.
    fn all_in(&self, fits: fn(&Block) -> bool) -> bool {
        let mut lines: Vec<usize> = self.touched().filter(|l| !self.front(*l)).collect();
        if lines.iter().all(|l| self.blank(*l)) {
            lines = self.touched().collect();
        }
        if lines.iter().any(|l| !self.blank(*l)) {
            lines.retain(|l| !self.blank(*l));
        }
        !lines.is_empty() && lines.iter().all(|l| self.block(*l).is_some_and(fits))
    }

    /// The line is in a quote, maybe without its own `>`: then it goes on with a paragraph that has one.
    /// `first`: the first line of the last paragraph and the answer for it, not to read a long one again for every line.
    fn quoted(&self, line: usize, first: &mut Option<(usize, bool)>) -> bool {
        let marked = |l: usize| self.prefix(l).quote.is_some();
        let mut first = |l: usize| match *first {
            Some((of, marked)) if of == l => marked,
            _ => first.insert((l, marked(l))).1,
        };
        marked(line) || self.lines[line].quotes > 0 && self.block(line).is_some_and(|b| first(b.first))
    }

    /// The list of a line as the host reads it: only by the start of the line. Not in code, tables and rules.
    fn list(&self, line: usize) -> Option<List> {
        let rule = |b: &Block| matches!(b.kind, BlockKind::Rule) && self.lines[line].items == 0;
        if self.block(line).is_some_and(|b| b.closed_to_blocks() || b.underline(line) || rule(b)) {
            return None;
        }
        let text = self.source(line).trim_start_matches([' ', '\t']);
        // Up to nine digits and the character after them.
        let n = marker(text).filter(|n| *n <= 10)?;
        let rest = text[n..].strip_prefix([' ', '\t'])?;
        let task = ["[ ]", "[x]", "[X]"].iter().find_map(|t| rest.strip_prefix(t));
        Some(match task {
            _ if n > 1 => List::Numbered,
            Some(rest) if rest.is_empty() || rest.starts_with([' ', '\t']) => List::Check,
            _ => List::Bulleted,
        })
    }

    fn blocks_allowed(&self) -> bool {
        !self.selection.is_empty() && !self.all_in(Block::closed_to_blocks)
    }

    fn prefix(&self, line: usize) -> Prefix {
        let l = &self.lines[line];
        let bytes = self.text.as_bytes();
        let end = l.text.end;
        let skip = |mut i: usize| {
            while i < end && matches!(bytes[i], b' ' | b'\t') {
                i += 1;
            }
            i
        };
        let (mut quotes, mut items) = (l.quotes, l.items);
        let start = l.text.start;
        let mut p = Prefix { tail: start, free: start, hashes: start, content: start, ..Prefix::default() };
        if self.is_over() {
            return p;
        }
        let (mut i, mut marked) = (start, false);
        loop {
            i = skip(i);
            if quotes > 0 && i < end && bytes[i] == b'>' {
                quotes -= 1;
                let after = i + 1 + usize::from(i + 1 < end && bytes[i + 1] == b' ');
                if p.quote.is_none() {
                    p.quote = Some(i..after);
                    p.leading = !marked;
                }
                p.tail = after;
                p.free = after;
                p.marker = false;
                p.definition = false;
                i = after;
            } else if let Some(n) = marker(&self.text[i..end]).or(definition(&self.text[i..end])).filter(|_| items > 0)
            {
                items -= 1;
                marked = true;
                p.marker = true;
                p.definition = bytes[i] == b':';
                i += n;
            } else if let Some(n) = note_label(&self.text[i..end]).filter(|_| items > 0) {
                items -= 1;
                marked = true;
                i = skip(i + n);
                p.free = i;
                p.marker = false;
                p.definition = false;
            } else {
                break;
            }
        }
        if l.task && self.text[i..end].starts_with('[') {
            i = skip((i + 3).min(end));
        }
        p.hashes = i;
        if matches!(self.block(line), Some(Block { kind: BlockKind::Text(Some(h)), .. }) if !h.setext) {
            i = skip(i + self.text[i..end].bytes().take_while(|b| *b == b'#').count());
        }
        p.content = i;
        self.spend(i - start);
        p
    }

    /// `{#name}` of the heading, if it is in this line.
    fn name(&self, line: usize) -> Option<&Bytes> {
        let inside = |n: &&Bytes| self.lines[line].text.start <= n.start && n.end <= self.lines[line].text.end;
        self.block(line)?.name.as_ref().filter(inside)
    }

    /// Text of a line that can be formatted: without markers, spaces around, `{#name}` and closing `#`.
    fn content(&self, line: usize, p: &Prefix) -> Bytes {
        if let Some(name) = self.name(line).filter(|n| p.content <= n.start) {
            return p.content..p.content + self.text[p.content..name.start].trim_end().len();
        }
        let mut text = self.text[p.content..self.lines[line].text.end].trim_end();
        if matches!(self.block(line), Some(Block { kind: BlockKind::Text(Some(h)), .. }) if h.closed) {
            text = text.trim_end_matches('#').trim_end();
        }
        p.content..p.content + text.len()
    }

    /// The same for every cell of a row, or for the whole line.
    fn contents(&self, line: usize) -> Vec<Bytes> {
        match self.block(line) {
            Some(b) if b.underline(line) => Vec::new(),
            Some(Block { kind: BlockKind::Text(_), .. }) => vec![self.content(line, &self.prefix(line))],
            Some(Block { kind: BlockKind::Table(cells), .. }) => {
                let row = &cells[cells.partition_point(|c| c.0 < line)..];
                row.iter().take_while(|c| c.0 == line).map(|c| c.1.clone()).collect()
            }
            _ => Vec::new(),
        }
    }

    fn trim(&self, r: Bytes) -> Bytes {
        let text = &self.text[r.clone()];
        let start = r.end - text.trim_start().len();
        start..(r.start + text.trim_end().len()).max(start)
    }

    // ---- Bold, italic, strikethrough, highlight, code -----------------------------------------------------------------

    /// Pieces of the selected text, or cursors when nothing is selected, with their blocks.
    fn places(&self, style: Style) -> Vec<(Option<usize>, Bytes)> {
        if self.selection.iter().all(Range::is_empty) {
            let cursors = self.selection.iter().filter_map(|s| self.cursor(s.start));
            return cursors.map(|at| (self.lines[self.line_at(at)].block, at..at)).collect();
        }
        let (mut out, mut marks) = (Vec::new(), Vec::new());
        for s in self.selection.iter().filter(|s| !s.is_empty()) {
            let (first, last) = self.span_lines(s);
            for line in first..=last {
                if self.is_over() {
                    return Vec::new();
                }
                for part in self.contents(line) {
                    let part = part.start.max(s.start)..part.end.min(s.end);
                    if part.start >= part.end || self.text[part.clone()].trim().is_empty() {
                        continue;
                    }
                    let block = self.lines[line].block;
                    let part = self.without_halves(style, block, part);
                    if part.is_empty() { &mut marks } else { &mut out }.push((block, part));
                }
            }
        }
        // Only marks are selected: the same as a cursor there.
        if out.is_empty() {
            marks
        } else {
            out
        }
    }

    /// Without spaces at the edges, and without marks there if their other half is not in the range.
    fn without_halves(&self, style: Style, block: Option<usize>, mut r: Bytes) -> Bytes {
        loop {
            let mut next = self.trim(r.clone());
            for s in self.near(block, &r) {
                if !overlap(&s.outer, &next) || contains(&next, &s.outer) {
                    continue;
                }
                for m in s.marks() {
                    if m.contains(&next.start) {
                        next.start = m.end.min(next.end);
                    }
                    if m.start < next.end && next.end <= m.end {
                        next.end = m.start.max(next.start);
                    }
                }
            }
            // A backslash at the end would take away the meaning of the mark after it.
            if style != Style::Code && escaped(&self.text[next.clone()], next.len()) {
                next.end -= 1;
            }
            if next == r {
                return r;
            }
            r = next;
        }
    }

    /// The nearest place of the line where text can be. `None`: there is none.
    fn cursor(&self, at: usize) -> Option<usize> {
        let line = self.line_at(at);
        // Marks without a text between them may look like a rule or like the start of a code block.
        if self.only_marks(line, at) {
            return Some(at);
        }
        let mut parts = self.contents(line);
        if let Some(Block { kind: BlockKind::Text(h), .. }) = self.block(line) {
            // After a space at the end of the line too.
            if let Some(part) =
                parts.first_mut().filter(|_| !h.as_ref().is_some_and(|h| h.closed) && self.name(line).is_none())
            {
                part.end = self.lines[line].text.end;
            }
        }
        if let Some(part) = parts.iter().find(|p| at <= p.end).or(parts.last()) {
            return Some(at.clamp(part.start, part.end));
        }
        let content = self.prefix(line).content;
        let empty = self.block(line).is_none() && self.text[content..self.lines[line].text.end].trim().is_empty();
        empty.then_some(at.max(content))
    }

    fn only_marks(&self, line: usize, at: usize) -> bool {
        // Whatever follows `~~~~` in its line, all of it is a start of a code block.
        let whole = match self.block(line) {
            Some(Block { kind: BlockKind::Rule, .. }) => true,
            // `====` under a text.
            Some(b) if b.underline(line) => true,
            Some(Block { kind: BlockKind::Code { fenced: true, closed: false, .. }, first, .. }) if *first == line => {
                false
            }
            _ => return false,
        };
        let Some((_, marks)) = self.surrounding(None, &(at..at)).pop() else {
            return false;
        };
        let text = &self.lines[line].text;
        let before = only_markers(&self.text[text.start..marks[0].start]);
        before && (!whole || self.text[marks[1].end..text.end].trim().is_empty())
    }

    /// Marks right around a range that the parser did not take for marks, from the inner ones out.
    fn surrounding(&self, block: Option<usize>, r: &Bytes) -> Vec<(Style, [Bytes; 2])> {
        let line = &self.lines[self.line_at(r.start)].text;
        let spans = self.near(block, r);
        let (mut start, mut end) = (r.start, r.end);
        let mut out = Vec::new();
        loop {
            if !self.spend(spans.len()) {
                return Vec::new();
            }
            // Past the marks that the parser knows.
            if let Some(s) = spans.iter().find(|s| s.inner == (start..end) && s.outer != s.inner) {
                (start, end) = (s.outer.start, s.outer.end);
                continue;
            }
            let last = self.text[line.start.min(start)..start].chars().next_back();
            let Some(c) = last.filter(|c| "*~`=".contains(*c)) else { break };
            let before = &self.text[line.start..start];
            let text = before.trim_end_matches(c);
            let slashes = text.len() - text.trim_end_matches('\\').len();
            let left = before.len() - text.len() - slashes % 2;
            let after = &self.text[end.min(line.end)..line.end];
            let right = after.len() - after.trim_start_matches(c).len();
            if !self.spend(left + right + slashes) {
                return Vec::new();
            }
            let mut n = left.min(right);
            let marks = |n: usize| [start - n..start, end..end + n];
            let known = |m: &Bytes| spans.iter().any(|s| s.marks().iter().any(|k| overlap(k, m)));
            if n == 0 || marks(n).iter().any(known) {
                break;
            }
            match c {
                '`' => out.push((Style::Code, marks(n))),
                // Not a part of a longer line.
                '=' if (left, right) != (2, 2) => break,
                '=' => out.push((Style::Highlight, marks(n))),
                // One of them does not strike out.
                '~' if n < 2 => break,
                '~' => {
                    n = 2;
                    out.push((Style::Strike, marks(n)));
                }
                _ => {
                    n = n.min(3);
                    if n != 2 {
                        out.push((Style::Italic, marks(1)));
                    }
                    if n != 1 {
                        out.push((Style::Bold, [start - n..start - n + 2, end + n - 2..end + n]));
                    }
                }
            }
            (start, end) = (start - n, end + n);
            if left != right {
                break;
            }
        }
        out
    }

    /// Nodes of a block; in a table, only of the row with `at`.
    fn spans(&self, block: Option<usize>, at: usize) -> &[Span] {
        let Some(block) = block.map(|b| &self.blocks[b]) else {
            return &[];
        };
        let BlockKind::Table(_) = block.kind else {
            return &block.spans;
        };
        let row = &self.lines[self.line_at(at)].text;
        let first = block.spans.partition_point(|s| s.outer.start < row.start);
        let last = block.spans.partition_point(|s| s.outer.start < row.end);
        &block.spans[first..last]
    }

    /// Nodes in the lines of a range, and around them. A long paragraph is not looked through for every line of it.
    fn near(&self, block: Option<usize>, r: &Bytes) -> Vec<&Span> {
        let Some(block) = block.map(|b| &self.blocks[b]) else {
            return Vec::new();
        };
        if self.is_over() {
            return Vec::new();
        }
        let look = |_n: usize| {
            #[cfg(test)]
            self.looked.set(self.looked.get() + _n);
        };
        let (start, end) = (self.lines[self.line_at(r.start)].text.start, self.lines[self.line_at(r.end)].text.end);
        let before = |s: &Span, at: usize| {
            look(1);
            s.outer.start < at
        };
        let first = block.spans.partition_point(|s| before(s, start));
        let last = first + block.spans[first..].partition_point(|s| before(s, end));
        let around = core::iter::successors(first.checked_sub(1), |i| block.spans[*i].parent);
        let around = around.take_while(|_| self.spend(STEPS_UP)).map(|i| &block.spans[i]);
        let mut out: Vec<&Span> = around.filter(|s| s.outer.end > start).collect();
        if !self.spend(last - first) {
            return Vec::new();
        }
        out.reverse();
        out.extend(&block.spans[first..last]);
        look(out.len());
        out
    }

    fn targets(&self, style: Style) -> Vec<(Option<usize>, Target)> {
        self.places(style).into_iter().map(|(block, r)| (block, self.target(style, block, r))).collect()
    }

    fn target(&self, style: Style, block: Option<usize>, r: Bytes) -> Target {
        let pair = || self.surrounding(block, &r).into_iter().find(|p| p.0 == style).map(|p| Target::Pair(p.1));
        if !r.is_empty() {
            if self.covered(style, block, &r) {
                return Target::On(r);
            }
            // `==` around a text may belong to two comparisons: `x==1 or y==2`.
            return pair().filter(|_| style != Style::Highlight).unwrap_or(Target::Off(r));
        }
        if let Some(pair) = pair() {
            return pair;
        }
        let word = self.word(block, r.start);
        let at = self.outside_marks(block, r.start);
        let spans = self.near(block, &(at..at));
        let on = |word: &Bytes| {
            let span = spans.iter().find(|s| s.is(style) && (strictly(&s.outer, at) || contains(&s.outer, word)));
            span.map(|s| Target::On(s.outer.clone()))
        };
        if !word.is_empty() {
            return on(&word).unwrap_or(Target::Off(word));
        }
        let near = |s: &&&Span| s.is(style) && s.outer.start <= at && at <= s.outer.end;
        let near = spans.iter().find(near).map(|s| Target::On(s.outer.clone()));
        // Nothing goes between a backslash and the character that it escapes.
        if near.is_none() && escaped(self.text, at) && self.text[at..].starts_with(|c: char| c.is_ascii_punctuation()) {
            return self.target(style, block, at - 1..at - 1);
        }
        near.unwrap_or(Target::Empty(at))
    }

    /// The word at a cursor, without marks. In what cannot be formatted in part, all of it.
    fn word(&self, block: Option<usize>, at: usize) -> Bytes {
        let spans = self.near(block, &(at..at));
        let solid = |s: &&&Span| {
            let link = matches!(s.kind, SpanKind::Link(..)) && s.marks().iter().any(|m| strictly(m, at));
            link || s.atom() && strictly(&s.outer, at)
        };
        if let Some(s) = spans.iter().find(solid) {
            return s.outer.clone();
        }
        let at = self.outside_marks(block, at);
        let word = self.bare_word(block, at);
        if !word.is_empty() {
            return word;
        }
        // Marks are hidden in the document: a cursor next to them is next to the word inside.
        type Edge = fn(&Span) -> (usize, usize);
        let edges: [Edge; 2] = [|s| (s.outer.start, s.inner.start), |s| (s.outer.end, s.inner.end)];
        for edge in edges {
            let mut near = at;
            let inner = |near| spans.iter().find(|s| !s.inner.is_empty() && edge(s).0 == near && edge(s).1 != near);
            let next = |near| if self.spend(spans.len()) { inner(near) } else { None };
            while let Some(s) = next(near) {
                if s.is(Style::Code) {
                    return s.outer.clone();
                }
                near = edge(s).1;
            }
            let word = self.bare_word(block, near);
            if !word.is_empty() {
                return word;
            }
            // An emoji is a word of one sign.
            if let Some(s) = spans.iter().find(|s| s.kind == SpanKind::Emoji && edge(s).0 == near) {
                return s.outer.clone();
            }
        }
        at..at
    }

    fn bare_word(&self, block: Option<usize>, at: usize) -> Bytes {
        let spans = self.near(block, &(at..at));
        let free = |i: usize| {
            let taken = |s: &&Span| s.marks().iter().any(|m| m.contains(&i)) || s.atom() && s.outer.contains(&i);
            self.spend(spans.len()) && !spans.iter().any(taken)
        };
        let line = &self.lines[self.line_at(at)].text;
        let word = |(i, c): &(usize, char)| in_word(*c) && free(*i);
        let before = self.text[line.start..at].char_indices().rev().map(|(i, c)| (line.start + i, c));
        let after = self.text[at..line.end].char_indices().map(|(i, c)| (at + i, c));
        let start = before.take_while(word).last().map_or(at, |c| c.0);
        start..after.take_while(word).last().map_or(at, |(i, c)| i + c.len_utf8())
    }

    /// A cursor between the characters of a mark goes to the text next to it.
    fn outside_marks(&self, block: Option<usize>, at: usize) -> usize {
        self.near(block, &(at..at)).iter().fold(at, |at, s| {
            let [open, close] = s.marks();
            match at {
                at if strictly(&open, at) => open.end,
                at if strictly(&close, at) => close.start,
                at => at,
            }
        })
    }

    /// FR-W15: all the text of the range has the style. Marks and spaces do not count.
    fn covered(&self, style: Style, block: Option<usize>, r: &Bytes) -> bool {
        let spans = self.near(block, r);
        let mut at = r.start;
        let mut found = false;
        while at < r.end {
            if !self.spend(spans.len()) {
                return false;
            }
            let inside = spans.iter().filter(|s| s.is(style) && s.inner.contains(&at)).map(|s| s.inner.end).max();
            let mark = || spans.iter().flat_map(|s| s.marks()).find(|m| m.contains(&at)).map(|m| m.end);
            let c = self.text[at..].chars().next().unwrap_or(' ');
            at = match inside {
                Some(end) => {
                    found = true;
                    end
                }
                None if c.is_whitespace() => at + c.len_utf8(),
                // A backslash before a space gets no marks either.
                None if c == '\\' && style != Style::Code && self.lone_backslash(at) => at + 1,
                // Nor does `=` without a word next to it.
                None if c == '=' && style == Style::Highlight => at + 1,
                None => match mark() {
                    Some(end) => end,
                    None => return false,
                },
            };
        }
        found || spans.iter().any(|s| s.is(style) && overlap(&s.outer, r))
    }

    /// Marks right after it would be escaped, and there is nothing else to put them around.
    fn lone_backslash(&self, at: usize) -> bool {
        !escaped(self.text, at) && self.text[at + 1..].starts_with(char::is_whitespace)
    }

    fn style(&self, style: Style) -> Result<Option<Change>, TooHard> {
        let targets = self.targets(style);
        let remove = targets.iter().all(|t| matches!(t.1, Target::On(_) | Target::Pair(_)));
        let mut selection = self.selection.clone();
        let cursors = selection.iter().all(Range::is_empty);
        // A cursor in the marker of a line goes to where the empty pair will be.
        for s in selection.iter_mut().filter(|_| cursors) {
            let Some(at) = self.cursor(s.start) else { continue };
            if let Target::Empty(at) = self.target(style, self.lines[self.line_at(at)].block, at..at) {
                *s = at..at;
            }
        }
        let mut ops = Ops::default();
        // Ranges of one block are changed together: they may share a node.
        let mut ranges: Vec<(Option<usize>, Vec<Bytes>)> = Vec::new();
        let mut push = |block, r: Bytes| match ranges.last_mut() {
            Some(last) if last.0 == block => last.1.push(r),
            _ => ranges.push((block, vec![r])),
        };
        for (block, target) in targets {
            match target {
                Target::Pair(marks) if remove => marks.into_iter().for_each(|m| ops.delete(m)),
                // With one more `=` next to it nothing typed inside would be highlighted.
                Target::Empty(at)
                    if style == Style::Highlight
                        && (self.text[..at].ends_with('=') || self.text[at..].starts_with('=')) =>
                {
                    return Err(TooHard);
                }
                Target::Empty(at) => {
                    // `-` and `#` need a space after them.
                    let line = self.line_at(at);
                    let before = &self.text[self.lines[line].text.start..at];
                    let tight =
                        at == self.prefix(line).content && !before.is_empty() && !before.ends_with([' ', '\t', '>']);
                    let mark = Self::mark(style);
                    // A backslash right before the mark would take away its meaning.
                    let gap = match escaped(self.text, at) {
                        true => "\\",
                        false if tight => " ",
                        false => "",
                    };
                    let open = format!("{gap}{mark}");
                    ops.insert(at, Side::Pair(open.len()), format!("{open}{mark}"));
                }
                Target::On(r) if remove => push(block, r),
                Target::Off(r) => push(block, r),
                Target::Pair(_) | Target::On(_) => {}
            }
        }
        if !remove {
            ranges.iter().for_each(|(block, ranges)| self.add(style, *block, ranges.clone(), &mut ops));
            return self.finish_style(style, ops, &selection);
        }
        for _ in 0..ROUNDS {
            let mut ops = ops.clone();
            ranges.iter().for_each(|(block, ranges)| self.remove(style, *block, ranges.clone(), &mut ops));
            // In `*a (*b*) c*` the marks around the rest would keep the style of `b`: it goes away from the whole node.
            if !self.widen(style, &mut ranges, &ops) {
                return self.finish_style(style, ops, &selection);
            }
            if self.is_over() {
                break;
            }
        }
        Err(TooHard)
    }

    /// `==` is also a comparison: around `x==1` the parser would highlight only `x`, and the next press would take `==` out
    /// of the text. Nothing is changed when the marks of highlights would be others than the old ones that stay and the
    /// new ones. Nor when an index or an emoji would be lost: `~~` next to `~` is not read, and `*a*:cat:` without its
    /// `*` is the text `a:cat:`. Code shows everything inside as it is.
    fn finish_style(&self, style: Style, mut ops: Ops, selection: &[Bytes]) -> Result<Option<Change>, TooHard> {
        let want = (style == Style::Highlight).then(|| ops.highlights(self.highlights()));
        // An empty pair changes no index, but at the start of a line `~~~~` is a fence until something is typed inside.
        let has_pair = ops.inserted.iter().any(|i| matches!(i.1, Side::Pair(_)));
        let kept = if style == Style::Code || has_pair { 0 } else { self.kept() };
        let Some(change) = ops.finish(self, selection) else {
            // Nothing but `=` and marks is selected.
            return if style == Style::Highlight { Err(TooHard) } else { Ok(None) };
        };
        if want.is_some() || kept > 0 {
            let text = self.applied(&change);
            let new = Page::with_steps(&text, &[], self.left.clone());
            if want.is_some_and(|w| w != new.highlights()) || kept > new.kept() {
                return Err(TooHard);
            }
        }
        Ok(Some(change))
    }

    /// Indexes and emoji: no button may break them.
    fn kept(&self) -> usize {
        let spans = self.blocks.iter().flat_map(|b| &b.spans);
        spans.filter(|s| matches!(s.kind, SpanKind::Script(_) | SpanKind::Emoji)).count()
    }

    /// Where the marks of highlights start.
    fn highlights(&self) -> Vec<usize> {
        let spans = self.blocks.iter().flat_map(|b| &b.spans).filter(|s| s.is(Style::Highlight));
        let mut out: Vec<usize> = spans.flat_map(Span::marks).map(|m| m.start).collect();
        out.sort_unstable();
        out
    }

    /// Ranges that would still have the style after `ops` get all of their nodes. `false`: there are none.
    fn widen(&self, style: Style, ranges: &mut [(Option<usize>, Vec<Bytes>)], ops: &Ops) -> bool {
        // Only a part of a node may keep the style.
        let mut parts: Vec<(&mut Bytes, Bytes)> = Vec::new();
        for (block, ranges) in ranges {
            for r in ranges {
                let spans = self.near(*block, r);
                let hit = spans.iter().filter(|s| s.is(style) && overlap(&s.outer, r));
                let whole = hit.fold(r.clone(), |w, s| w.start.min(s.outer.start)..w.end.max(s.outer.end));
                if whole != *r {
                    parts.push((r, whole));
                }
            }
        }
        if parts.is_empty() {
            return false;
        }
        let old: Vec<Bytes> = parts.iter().map(|p| p.0.clone()).collect();
        let mut left = vec![true; parts.len()];
        if let Some(change) = ops.clone().finish(self, &old) {
            let text = self.applied(&change);
            let new = Page::with_steps(&text, &change.selection, self.left.clone());
            for (left, r) in left.iter_mut().zip(&new.selection) {
                let block = new.lines[new.line_at(r.start)].block;
                *left = new.near(block, r).iter().any(|s| s.is(style) && overlap(&s.inner, r));
            }
        }
        let wider = left.contains(&true);
        parts.into_iter().zip(left).filter(|p| p.1).for_each(|((r, whole), _)| *r = whole);
        wider
    }

    /// The new text of the document.
    fn applied(&self, change: &Change) -> String {
        let mut text = String::new();
        let mut from = 0;
        for e in &change.edits {
            text.push_str(&self.text[from..self.map.index.to_utf8(e.range.start)]);
            text.push_str(&e.text);
            from = self.map.index.to_utf8(e.range.end());
        }
        text.push_str(&self.text[from..]);
        text
    }

    fn mark(style: Style) -> &'static str {
        match style {
            Style::Bold => "**",
            Style::Italic => "*",
            Style::Strike => "~~",
            Style::Highlight => HIGHLIGHT,
            Style::Code => "`",
        }
    }

    fn add(&self, style: Style, block: Option<usize>, mut ranges: Vec<Bytes>, ops: &mut Ops) {
        // Two ranges may become one, and its ends together may be where the marks of neither could be: it grows again.
        loop {
            let count = ranges.len();
            let mut merged: Vec<Bytes> = Vec::new();
            for mut r in ranges {
                // The same style inside and next to the range becomes one with it.
                loop {
                    let spans = self.near(block, &r);
                    let mut next = self.whole_scripts(style, block, self.whole_atoms(&spans, r.clone()), false);
                    for s in &spans {
                        let same = s.is(style) && s.outer.start <= next.end && next.start <= s.outer.end;
                        if same || self.glued(style, &spans, s, &next) {
                            next = next.start.min(s.outer.start)..next.end.max(s.outer.end);
                        }
                    }
                    if style == Style::Highlight {
                        next = self.whole_words(block, next);
                    }
                    if next == r || !self.spend(0) {
                        break;
                    }
                    r = next;
                }
                match merged.last_mut() {
                    Some(last) if r.start <= last.end => *last = last.start.min(r.start)..last.end.max(r.end),
                    _ => merged.push(r),
                }
            }
            ranges = merged;
            if ranges.len() == count {
                break;
            }
        }
        for r in ranges {
            let spans = self.near(block, &r);
            let gone: Vec<&Span> = spans.iter().copied().filter(|s| s.is(style) && contains(&r, &s.outer)).collect();
            gone.iter().flat_map(|s| s.marks()).for_each(|m| ops.delete(m));
            self.wrap(style, &spans, &gone, r, ops);
        }
    }

    fn remove(&self, style: Style, block: Option<usize>, ranges: Vec<Bytes>, ops: &mut Ops) {
        let whole = |r: Bytes| match style {
            // Code may be removed from a part of its text.
            Style::Code => r,
            Style::Highlight => self.whole_words(block, self.whole_atoms(&self.near(block, &r), r)),
            _ => self.whole_atoms(&self.near(block, &r), r),
        };
        let whole = |r: Bytes| self.whole_scripts(style, block, whole(r), true);
        let ranges: Vec<Bytes> = ranges.into_iter().map(whole).collect();
        let hit = |r: &Bytes| {
            let mut spans = self.near(block, r);
            spans.retain(|s| s.is(style) && overlap(&s.outer, r));
            spans
        };
        // The outermost nodes.
        let mut nodes: Vec<&Span> = ranges.iter().flat_map(hit).collect();
        nodes.sort_by_key(|s| (s.outer.start, core::cmp::Reverse(s.outer.end)));
        nodes.dedup_by(|next, last| contains(&last.outer, &next.outer));
        for s in nodes {
            let gone = |r: &Bytes| {
                let mut spans = self.near(block, r);
                spans.retain(|g| g.is(style) && contains(&s.outer, &g.outer));
                spans
            };
            gone(&s.outer).iter().flat_map(|s| s.marks()).for_each(|m| ops.delete(m));
            // What is left of it.
            let mut left = |r: Bytes| {
                if r.start < r.end {
                    self.wrap(style, &self.near(block, &r), &gone(&r), r, ops);
                }
            };
            let mut from = s.inner.start;
            let first = ranges.partition_point(|r| r.end <= s.outer.start);
            for r in ranges[first..].iter().take_while(|r| r.start < s.outer.end) {
                left(from..r.start.min(s.inner.end));
                from = from.max(r.end);
            }
            left(from..s.inner.end);
        }
    }

    /// The parser reads `==` between letters only around a part of one word, and never next to one more `=`: such a range
    /// takes the words at its ends.
    fn whole_words(&self, block: Option<usize>, range: Bytes) -> Bytes {
        let spans = self.near(block, &range);
        // Not a part of a mark, and not after a backslash.
        let equals = |at: usize| {
            let plain = self.text.as_bytes().get(at) == Some(&b'=') && !escaped(self.text, at);
            plain && self.spend(spans.len()) && !spans.iter().any(|s| s.marks().iter().any(|m| m.contains(&at)))
        };
        let mut r = range.clone();
        if equals(r.start) || r.start > 0 && equals(r.start - 1) {
            while r.start > 0 && equals(r.start - 1) {
                r.start -= 1;
            }
            r.start = self.bare_word(block, r.start).start;
        }
        if equals(r.end) || r.end > 0 && equals(r.end - 1) {
            while equals(r.end) {
                r.end += 1;
            }
            r.end = self.bare_word(block, r.end).end;
        }
        if !highlights(self.text, &r) {
            r = self.bare_word(block, r.start).start..self.bare_word(block, r.end).end;
        }
        // There is no word next to `=`.
        while r.start < r.end && equals(r.start) {
            r.start += 1;
        }
        while r.start < r.end && equals(r.end - 1) {
            r.end -= 1;
        }
        r = self.trim(r);
        if r.is_empty() {
            range
        } else {
            r
        }
    }

    /// Marks of a style never come between the marks of an index and its text, and the parser has to read them where they
    /// are: such a range takes the whole index, and the word that it belongs to where `**` could not be next to it.
    /// So does a reference to a footnote. `rest`: marks may come around what is next to the range, too.
    fn whole_scripts(&self, style: Style, block: Option<usize>, range: Bytes, rest: bool) -> Bytes {
        let mut r = range;
        loop {
            let spans = self.near(block, &r);
            let scripts = spans.iter().filter_map(|s| match s.kind {
                SpanKind::Script(mark) => Some((*s, mark)),
                // Its brackets are punctuation characters next to a word, as `^` is.
                SpanKind::Note => Some((*s, SUPERSCRIPT)),
                _ => None,
            });
            if !self.spend(spans.len()) || scripts.clone().next().is_none() {
                return r;
            }
            // Three `~` in a row are not marks.
            let three = |mark| style == Style::Strike && mark == SUBSCRIPT;
            let touches = |m: &Bytes| [r.start, r.end].iter().any(|at| m.start <= *at && *at <= m.end);
            let taken = scripts.clone().find(|(s, mark)| {
                let inside = contains(&r, &s.outer);
                s.crosses(&r) || !inside && three(*mark) && s.marks().iter().any(touches)
            });
            if let Some((s, _)) = taken {
                r = r.start.min(s.outer.start)..r.end.max(s.outer.end);
                continue;
            }
            // Code goes around anything.
            if style == Style::Code {
                return r;
            }
            // The other side of the edge, when there is an index on one side of it and a text on the other.
            let known = |at: usize| spans.iter().find(|s| s.marks().iter().any(|m| m.contains(&at)));
            let text = |c: Option<(usize, char)>| c.filter(|(_, c)| !c.is_whitespace());
            let before = |at: usize| text(self.text[..at].char_indices().next_back());
            let after = |at: usize| text(self.text[at..].chars().next().map(|c| (at, c)));
            let glued = |at: usize, inner: Option<(usize, char)>, outer: Option<(usize, char)>, ends: bool| {
                let Some((i, c)) = outer else { return false };
                let word = |c: char, i: usize| !c.is_ascii_punctuation() || known(i).is_some();
                let edge = |mark: &str, (s, m): (&Span, &str)| {
                    m == mark && if ends { s.outer.end == at } else { s.outer.start == at }
                };
                let edge_beyond = |(s, m): (&Span, &str)| {
                    m == SUPERSCRIPT && if ends { s.outer.start == at } else { s.outer.end == at }
                };
                scripts.clone().any(|s| edge(SUPERSCRIPT, s) || three(SUBSCRIPT) && edge(SUBSCRIPT, s)) && word(c, i)
                    || rest && inner.is_some_and(|(i, c)| word(c, i)) && scripts.clone().any(edge_beyond)
            };
            let whole = |i: usize| match known(i) {
                Some(s) => s.outer.clone(),
                None => {
                    let word = self.bare_word(block, i);
                    word.start.min(i)..word.end.max(i + self.text[i..].chars().next().map_or(0, char::len_utf8))
                }
            };
            let mut next = r.clone();
            if glued(r.start, after(r.start), before(r.start), false) {
                next.start = before(r.start).map_or(r.start, |(i, _)| whole(i).start);
            }
            if glued(r.end, before(r.end), after(r.end), true) {
                next.end = after(r.end).map_or(r.end, |(i, _)| whole(i).end);
            }
            if next == r {
                return r;
            }
            r = r.start.min(next.start)..r.end.max(next.end);
        }
    }

    fn whole_atoms(&self, spans: &[&Span], mut r: Bytes) -> Bytes {
        for s in spans.iter().filter(|s| s.atom()) {
            if overlap(&s.outer, &r) {
                r = r.start.min(s.outer.start)..r.end.max(s.outer.end);
            }
        }
        r
    }

    /// The range crosses a mark in the middle of a word: `**` on both sides of that mark would not be read.
    fn glued(&self, style: Style, spans: &[&Span], s: &Span, r: &Bytes) -> bool {
        if style == Style::Code || !matches!(s.kind, SpanKind::Style(_)) || !s.crosses(r) {
            return false;
        }
        let [open, close] = s.marks();
        let known = |at: usize| spans.iter().any(|s| s.marks().iter().any(|m| m.contains(&at)));
        let mark = |at: usize| !self.spend(spans.len()) || known(at);
        let text = |c: Option<(usize, char)>| c.is_some_and(|(i, c)| !c.is_whitespace() && !mark(i));
        let after = |at: usize| self.text[at..].char_indices().next().map(|(i, c)| (at + i, c));
        contains(r, &open) && r.start < open.start && text(self.text[..open.start].char_indices().next_back())
            || contains(r, &close) && close.end < r.end && text(after(close.end))
    }

    /// Puts marks around the text of a range. A node that the range crosses is not broken: its marks stay outside.
    fn wrap(&self, style: Style, spans: &[&Span], gone: &[&Span], r: Bytes, ops: &mut Ops) {
        let in_code = |at: usize| gone.iter().any(|s| s.is(Style::Code) && strictly(&s.inner, at));
        // What is left of a code after its part before `r`: a backslash there was a plain character.
        let literal = in_code(r.start);
        let gone: Vec<Bytes> = gone.iter().flat_map(|s| s.marks()).filter(|m| !m.is_empty()).collect();
        let cut = |s: &&Span| s.crosses(&r) && self.spend(gone.len()) && !gone.contains(&s.marks()[0]);
        let mut cuts: Vec<Bytes> =
            spans.iter().copied().filter(cut).flat_map(Span::marks).filter(|m| overlap(m, &r)).collect();
        cuts.sort_by_key(|c| c.start);
        cuts.push(r.end..r.end);
        let mut from = r.start;
        for cut in cuts {
            if from < cut.start {
                self.wrap_piece(style, &gone, from..cut.start, literal && from == r.start, ops);
            }
            from = from.max(cut.end);
        }
    }

    /// `literal`: a backslash before the piece does not belong to its first character.
    fn wrap_piece(&self, style: Style, gone: &[Bytes], piece: Bytes, literal: bool, ops: &mut Ops) {
        let mut r = piece.clone();
        loop {
            if !self.spend(gone.len()) {
                return;
            }
            let mut next = self.trim(r.clone());
            for m in gone {
                if m.contains(&next.start) {
                    next.start = m.end.min(next.end);
                }
                if m.start < next.end && next.end <= m.end {
                    next.end = m.start.max(next.start);
                }
            }
            if style != Style::Code && escaped(&self.text[next.clone()], next.len()) {
                next.end -= 1;
            }
            if next == r {
                break;
            }
            r = next;
        }
        // A part of a word that would not be highlighted together with the rest.
        if style == Style::Highlight && self.glued_highlight(gone, &r) {
            r.end = r.start + self.text[r.clone()].trim_end_matches(crate::parse::is_word).len();
            r = self.trim(r);
        }
        if r.is_empty() {
            return;
        }
        // The backslash would take away the meaning of the new mark. Before a letter it is a plain character.
        if escaped(self.text, r.start) {
            if literal || !self.text[r.start..].starts_with(|c: char| c.is_ascii_punctuation()) {
                ops.insert(r.start - 1, Side::Close, "\\");
            } else {
                r.start -= 1;
            }
        }
        let mut mark = Self::mark(style).to_string();
        let (mut before, mut after) = ("", "");
        if style == Style::Code {
            let mut text = String::new();
            let mut from = r.start;
            let mut inside: Vec<&Bytes> = gone.iter().filter(|m| contains(&r, m)).collect();
            inside.sort_by_key(|m| m.start);
            for m in inside {
                text.push_str(&self.text[from..m.start.max(from)]);
                from = from.max(m.end);
            }
            text.push_str(&self.text[from..r.end]);
            mark = "`".repeat(backticks(&text) + 1);
            if text.starts_with('`') || text.ends_with('`') {
                (before, after) = (" ", " ");
            }
        }
        // The new marks replace the old ones there, and the selection goes inside.
        let find = |fits: &dyn Fn(&Bytes) -> bool| {
            let m = if self.spend(gone.len()) { gone.iter().find(|m| fits(m)) } else { None };
            m.cloned()
        };
        while let Some(m) = find(&|m| m.end == r.start && piece.start <= m.start) {
            r.start = m.start;
        }
        while let Some(m) = find(&|m| m.start == r.end && m.end <= piece.end) {
            r.end = m.end;
        }
        ops.insert(r.start, Side::Open, format!("{mark}{before}"));
        ops.insert(r.end, Side::Close, format!("{after}{mark}"));
    }

    /// `==` around a range that is left of a highlight would be between letters, with not only letters between them.
    fn glued_highlight(&self, gone: &[Bytes], r: &Bytes) -> bool {
        let is_gone = |at: usize| self.spend(gone.len()) && gone.iter().any(|m| m.contains(&at));
        let line = &self.lines[self.line_at(r.start)].text;
        let mut before = self.text[line.start..r.start].char_indices().rev().map(|(i, c)| (line.start + i, c));
        let mut after = self.text[r.end..].char_indices().map(|(i, c)| (r.end + i, c));
        let word = |c: Option<(usize, char)>| c.is_some_and(|(_, c)| crate::parse::is_word(c));
        word(before.find(|c| !is_gone(c.0)))
            && word(after.find(|c| !is_gone(c.0)))
            && !self.text[r.clone()].chars().all(crate::parse::is_word)
    }

    // ---- Headings ------------------------------------------------------------------------------------------

    /// The lines that become headings, one for a heading with `===`. Without a line with text, the first empty one.
    fn heading_lines(&self) -> Vec<usize> {
        let mut out: Vec<usize> = Vec::new();
        for line in self.touched() {
            if let Some(b @ Block { kind: BlockKind::Text(_), .. }) = self.block(line) {
                out.push(if b.setext() { b.first } else { line });
            }
        }
        out.sort_unstable();
        out.dedup();
        if out.is_empty() {
            let empty = |l: &usize| self.block(*l).is_none() && self.prefix(*l).content == self.lines[*l].text.end;
            out.extend(self.touched().next().filter(empty));
        }
        out
    }

    fn level(&self, line: usize) -> u8 {
        match self.block(line) {
            Some(Block { kind: BlockKind::Text(Some(h)), .. }) => h.level,
            _ => 0,
        }
    }

    fn heading(&self, level: u8) -> Option<Change> {
        let lines = self.heading_lines();
        // Without the marker of its item a nested line would become a block of code.
        // And how many footnotes are around a line: they keep their markers. Both are counted for all the lines at once.
        let mut nested = vec![0isize; self.lines.len() + 2];
        let mut notes = nested.clone();
        for &(first, last, marker) in &self.items {
            let depth = if self.text[marker..].starts_with('[') {
                &mut notes
            } else if lines.binary_search(&first).is_ok() {
                &mut nested
            } else {
                continue;
            };
            depth[first + 1] += 1;
            depth[last + 1] -= 1;
        }
        for depth in [&mut nested, &mut notes] {
            (1..depth.len()).for_each(|i| depth[i] += depth[i - 1]);
        }
        let mark = "#".repeat(level.into()) + " ";
        let mut ops = Ops::default();
        for &line in &lines {
            let p = self.prefix(line);
            let block = self.block(line);
            if level > 0 {
                let from = if p.marker || nested[line] > 0 {
                    // The indent of the footnotes around stays.
                    let start = &self.text[p.free..p.hashes];
                    let spaces = start.len() - start.trim_start_matches([' ', '\t']).len();
                    p.free + within(&start[..spaces], NOTE_INDENT * notes[line] as usize)
                } else {
                    p.hashes
                };
                ops.delete(from..p.content);
                ops.insert(p.content, Side::Open, mark.clone());
            } else {
                ops.delete(p.hashes..p.content);
                if p.hashes < p.content {
                    let text = &self.text[self.content(line, &p)];
                    let start = block_start(text, p.marker && !p.definition, line > 0 && !self.blank(line - 1));
                    start.into_iter().for_each(|n| ops.insert(p.content + n, Side::Close, "\\"));
                }
            }
            match block {
                Some(b) if b.setext() => {
                    for next in b.first + 1..b.last {
                        if level > 0 {
                            let end = self.content(next - 1, &self.prefix(next - 1)).end;
                            ops.insert(end, Side::Close, " ");
                            ops.delete(end..self.prefix(next).content);
                        }
                    }
                    ops.delete(self.lines[b.last - 1].text.end..self.lines[b.last].text.end);
                }
                Some(Block { kind: BlockKind::Text(Some(h)), .. }) if h.closed => {
                    let end = self.name(line).map_or(self.content(line, &p).end, |n| n.end);
                    ops.delete(end..self.lines[line].text.end);
                }
                _ => {}
            }
        }
        if level == 0 {
            self.keep_apart(&lines, &mut ops);
        }
        ops.finish(self, &self.selection)
    }

    /// An empty line after a former heading if `---` or `===` below would make it a heading again, or if it would take
    /// in a heading with `===` below. And a backslash before `:` below, or it would make the text a term.
    /// `lines`: those that become plain text after `ops`.
    fn keep_apart(&self, lines: &[usize], ops: &mut Ops) {
        // The last line of the text and of all the heading.
        let ends = |line: usize| match self.block(line) {
            Some(b) if b.setext() => (b.last - 1, b.last),
            _ => (line, line),
        };
        // A heading with `===` right below that stays one.
        let next_heading = |line: &usize| {
            let next = ends(*line).1 + 1;
            let heading =
                self.lines.get(next).and_then(|_| self.block(next)).is_some_and(|b| b.setext() && b.first == next);
            (heading && lines.binary_search(&next).is_err()).then_some(next)
        };
        let below: Vec<Option<usize>> = lines.iter().map(next_heading).collect();
        let at = |line: usize| self.lines[line].text.end..self.lines[line].text.end;
        let mut old: Vec<Bytes> = lines.iter().map(|l| at(ends(*l).0)).collect();
        old.extend(below.iter().flatten().map(|l| at(*l)));
        // The lines that have an empty line after them.
        let mut gaps = vec![false; self.lines.len()];
        let mut escaped = gaps.clone();
        // An empty line changes what is below: a line under a heading becomes text, which may have its own `===` next.
        loop {
            let Some(change) = ops.clone().finish(self, &old) else { return };
            let text = self.applied(&change);
            let new = Page::with_steps(&text, &change.selection, self.left.clone());
            let places: Vec<usize> = new.selection.iter().map(|s| new.line_at(s.start)).collect();
            let heading = |i: usize| new.block(*places.get(i)?).filter(|b| b.setext());
            let mut below_places = places.iter().skip(lines.len());
            // The text has become a term, on its own or with the lines below.
            let term = |(i, line): (usize, &usize)| {
                let is = |b: Option<&Block>| b.is_some_and(|b| b.term);
                (!is(self.block(*line)) && is(new.block(*places.get(i)?))).then_some(ends(*line).1)
            };
            let terms: Vec<Option<usize>> = lines.iter().enumerate().map(term).collect();
            let mut added = false;
            for last in terms.iter().flatten() {
                let Some(next) = (last + 1..self.lines.len()).find(|l| !self.blank(*l)) else { continue };
                let at = self.prefix(next).content;
                let colon = definition(&self.text[at..self.lines[next].text.end]).is_some();
                if colon && !std::mem::replace(&mut escaped[next], true) {
                    ops.insert(at, Side::Close, "\\");
                    added = true;
                }
            }
            if added {
                if !self.spend(text.len()) {
                    return;
                }
                continue;
            }
            for (i, line) in lines.iter().enumerate() {
                let taken = below[i]
                    .and_then(|_| below_places.next())
                    .is_some_and(|p| !new.block(*p).is_some_and(Block::setext));
                let again = heading(i).filter(|b| !b.underline(places[i])).and_then(|block| {
                    match lines.get(i + 1) {
                        // The next of these lines is under the heading now.
                        Some(next) if block.underline(places[i + 1]) => Some(next - 1),
                        // Several lines may be in one block: only after the last one.
                        Some(_) if places[i + 1] < block.last => None,
                        _ => Some(ends(*line).1),
                    }
                });
                let Some(last) = again.or_else(|| taken.then(|| ends(*line).1)).or(terms[i]) else { continue };
                if last + 1 < self.lines.len() && !std::mem::replace(&mut gaps[last], true) {
                    // The quotes around go on.
                    let quotes = &self.text[self.lines[last + 1].text.start..self.prefix(last + 1).tail];
                    let gap = format!("{}{}", self.newline(last), quotes.trim_end());
                    ops.insert(self.lines[last].text.end, Side::Close, gap);
                    added = true;
                }
            }
            if !added || !self.spend(text.len()) {
                return;
            }
        }
    }

    // ---- Quotes, blocks of code, rules ---------------------------------------------------------------------

    /// Whole lines of the selections: without empty ones around, and with all of a block that cannot be divided.
    fn groups(&self, whole: fn(&Block) -> bool) -> Vec<(usize, usize)> {
        let mut out: Vec<(usize, usize)> = Vec::new();
        for s in &self.selection {
            let (mut first, mut last) = self.span_lines(s);
            if (first..=last).any(|l| !self.blank(l)) {
                while self.blank(first) {
                    first += 1;
                }
                while self.blank(last) {
                    last -= 1;
                }
            }
            if let Some(b) = self.block(first).filter(|b| whole(b)) {
                first = b.first;
            }
            if let Some(b) = self.block(last).filter(|b| whole(b)) {
                last = b.last;
            }
            // The YAML block stays the first in the file.
            if let Some(b) = self.block(first).filter(|_| self.front(first)) {
                first = b.last + 1;
                while first < last && self.blank(first) {
                    first += 1;
                }
            }
            match out.last_mut() {
                _ if first > last => {}
                Some(o) if first <= o.1 + 1 && last + 1 >= o.0 => *o = (o.0.min(first), o.1.max(last)),
                _ => out.push((first, last)),
            }
        }
        out
    }

    /// Spaces that keep new marks inside the list item with all these lines.
    fn indent(&self, first: usize, last: usize) -> &'a str {
        let around = self.items.iter().rfind(|i| i.0 < first && last <= i.1);
        let Some((line, _, at)) = around else {
            return "";
        };
        let head = &self.text[self.lines[*line].text.start..*at];
        let rest = &self.text[*at..self.lines[*line].text.end];
        let mark = marker(rest).unwrap_or(1);
        let spaces = rest[mark..].bytes().take_while(|b| *b == b' ').count();
        let after = match note_label(rest) {
            Some(_) => NOTE_INDENT,
            None => mark + if (1..=4).contains(&spaces) { spaces } else { 1 },
        };
        let width = columns(&below_note(head)) + after;
        let mut common: Option<&str> = None;
        for l in (first..=last).filter(|l| !self.blank(*l) || first == last) {
            let source = self.source(l);
            let n = within(&source[..source.len() - source.trim_start_matches([' ', '\t']).len()], width);
            let same = common.map_or(n, |c| c.bytes().zip(source[..n].bytes()).take_while(|(a, b)| a == b).count());
            common = Some(&source[..same]);
        }
        common.unwrap_or("")
    }

    fn quote(&self) -> Option<Change> {
        let mut ops = Ops::default();
        if self.pressed(Button::Quote) {
            // The rest of a paragraph would stay in the quote without its first lines.
            for (first, last) in self.groups(|_| true) {
                (first..=last).filter_map(|l| self.prefix(l).quote).for_each(|q| ops.delete(q));
            }
        } else {
            for (first, last) in self.groups(|b| !matches!(b.kind, BlockKind::Text(_)) || b.setext()) {
                let indent = self.indent(first, last);
                for line in first..=last {
                    let p = self.prefix(line);
                    let text = &self.lines[line].text;
                    if self.blank(line) {
                        ops.delete(text.clone());
                        ops.insert(text.end, Side::Open, format!("{indent}>{}", if first == last { " " } else { "" }));
                    } else if p.quote.is_none() || !p.leading {
                        ops.insert(text.start + indent.len(), Side::Open, "> ");
                    }
                }
            }
        }
        ops.finish(self, &self.selection)
    }

    fn add_fences(&self) -> Option<Change> {
        let mut ops = Ops::default();
        for (first, last) in self.groups(|b| !matches!(b.kind, BlockKind::Text(_)) || b.setext()) {
            let nl = self.newline(first);
            let (start, end) = (self.start(first), self.lines[last].text.end);
            let fence = "`".repeat(3.max(backticks(&self.text[start..end]) + 1));
            let p = self.prefix(first);
            if first == last && p.content.max(start) == end {
                // An empty line, maybe of a quote or a list item: the block is inside.
                let marks = &self.text[start..end];
                let (from, before) = if marks.trim().is_empty() {
                    (start, self.indent(first, last).to_string())
                } else {
                    let marks = if marks.ends_with([' ', '\t']) { marks.to_string() } else { format!("{marks} ") };
                    (end, below_note(&marks).chars().map(|c| if c == '>' || c == '\t' { c } else { ' ' }).collect())
                };
                ops.delete(from..end);
                let gap = if marks.trim().is_empty() {
                    before.as_str()
                } else if marks.ends_with([' ', '\t']) {
                    ""
                } else {
                    " "
                };
                let open = format!("{gap}{fence}{nl}{before}");
                ops.insert(end, Side::Pair(open.len()), format!("{open}{nl}{before}{fence}"));
            } else {
                let indent = self.indent(first, last);
                ops.insert(start, Side::Open, format!("{indent}{fence}{nl}"));
                ops.insert(end, Side::Close, format!("{nl}{indent}{fence}"));
            }
        }
        ops.finish(self, &self.selection)
    }

    fn remove_fences(&self) -> Option<Change> {
        let mut blocks: Vec<usize> = self.touched().filter_map(|l| self.lines[l].block).collect();
        blocks.sort_unstable();
        blocks.dedup();
        let mut ops = Ops::default();
        for b in blocks.into_iter().map(|b| &self.blocks[b]) {
            let BlockKind::Code { fenced, closed, offset } = b.kind else { continue };
            let line = |l: usize| &self.lines[l].text;
            let start = self.start(b.first);
            let head = &self.text[start..line(b.first).end];
            let at = b.start - start;
            let fence = at + head[at..].len() - head[at..].trim_start_matches([' ', '\t']).len();
            let width = columns(&below_note(&head[..fence])).saturating_sub(if fenced { offset } else { 4 });
            // Where the code starts in a line: after the marks of the quotes and items around.
            let code = |l: usize, width: usize| {
                let source = self.source(l);
                let mut column = 0;
                let outside = |c: char| {
                    let out = column >= width || !" \t>".contains(c);
                    column = next_column(column, c);
                    out
                };
                line(l).start + source.find(outside).unwrap_or(source.len())
            };
            if !fenced {
                // Before the code of the first line: up to four columns of spaces and tabs, and nothing else.
                let column = |to: usize| columns(&below_note(&head[..to]));
                let mut indent = fence;
                while head[..indent].ends_with([' ', '\t']) && column(fence) - column(indent) < 4 {
                    indent -= 1;
                }
                for l in b.first..=b.last {
                    let from = if l == b.first { start + indent } else { code(l, width) };
                    let to = if l == b.first { start + fence } else { code(l, width + 4) };
                    ops.delete(from.min(to)..to);
                }
                continue;
            }
            let from = start + fence - offset.min(fence);
            let last = if closed { b.last - 1 } else { b.last };
            if last > b.first {
                let to = code(b.first + 1, width);
                let next = line(b.first + 1).start;
                // The same spaces and marks in both lines: the next line keeps its own, maybe with a cursor there.
                let same = self.text[start..from] == self.text[next..to];
                ops.delete(if same { start..next } else { from..to });
                ops.delete(line(last).end..line(b.last).end);
            } else {
                ops.delete(from..line(b.last).end);
            }
        }
        ops.finish(self, &self.selection)
    }

    /// The last line of the block with the end of the selection. `None`: a line after it would be code.
    fn rule_line(&self) -> Option<usize> {
        let line = self.selection.iter().map(|s| self.span_lines(s).1).max()?;
        match self.tops.iter().find(|t| t.0 <= line && line <= t.1) {
            Some((_, _, true)) => None,
            Some((_, last, _)) => (line..=*last).rev().find(|l| !self.blank(*l)).or(Some(line)),
            None if self.blank(line) => Some(line),
            // A definition of a link is not a block for the parser.
            None => (line..self.lines.len()).take_while(|l| !self.blank(*l) && self.lines[*l].block.is_none()).last(),
        }
    }

    fn rule(&self) -> Option<Change> {
        let line = self.rule_line()?;
        let nl = self.newline(line);
        let before = if self.blank(line) { "" } else { nl };
        let after = if self.lines.len() > line + 1 && self.blank(line + 1) { "" } else { nl };
        let mut ops = Ops::default();
        ops.insert(self.lines[line].text.end, Side::Close, format!("{before}{nl}---{after}"));
        ops.finish(self, &self.selection)
    }

    // ---- Links and images ----------------------------------------------------------------------------------

    /// `None`: not available. That is so for several selections and lines, and where Markdown is not read.
    fn spot(&self, button: Button) -> Option<Spot<'_>> {
        let ([s], Button::Link | Button::Image) = (self.selection.as_slice(), button) else {
            return None;
        };
        let selected = if s.is_empty() { s.clone() } else { self.trim(s.clone()) };
        let line = self.line_at(selected.start);
        if line != self.line_at(selected.end) {
            return None;
        }
        let selected = if selected.is_empty() {
            let at = self.cursor(selected.start)?;
            at..at
        } else {
            let parts = self.contents(line);
            let part = parts.iter().find(|p| overlap(p, &selected))?;
            let clipped = part.start.max(selected.start)..part.end.min(selected.end);
            // Only markers may be left out, not a part of another cell.
            if parts.iter().filter(|p| overlap(p, &selected)).count() > 1 {
                return None;
            }
            self.trim(clipped)
        };
        let block = self.lines[line].block;
        let spans = self.spans(block, selected.start);
        let mut range = selected.clone();
        let wanted = |s: &&Span| match s.kind {
            SpanKind::Link(..) => button == Button::Link,
            SpanKind::Image(..) => button == Button::Image,
            _ => false,
        };
        let inside = |s: &&Span| match range.is_empty() {
            true => strictly(&s.outer, range.start),
            false => contains(&s.outer, &range),
        };
        let mut span = spans.iter().filter(wanted).rfind(inside);
        if span.is_none() && range.is_empty() {
            let at = range.start;
            let word = self.word(block, at);
            if word.is_empty() || button == Button::Image {
                span = spans.iter().filter(wanted).find(|s| s.outer.start == at || s.outer.end == at);
            }
            if button == Button::Link {
                range = word;
            } else {
                let solid = |s: &&Span| {
                    strictly(&s.outer, at)
                        && (s.atom() || matches!(s.kind, SpanKind::Link(..)) && !contains(&s.inner, &range))
                };
                range = spans.iter().find(solid).map_or(range.clone(), |s| s.outer.end..s.outer.end);
            }
            if range.is_empty() {
                let at = self.outside_marks(block, range.start);
                range = at..at;
            }
        }
        if let Some(span) = span {
            return Some(Spot { block, span: Some(span), range: span.outer.clone(), selected });
        }
        // Brackets take whole nodes.
        let crossed = |r: &Bytes| spans.iter().find(|s| self.spend(0) && !r.is_empty() && s.crosses(r));
        while let Some(s) = crossed(&range) {
            range = range.start.min(s.outer.start)..range.end.max(s.outer.end);
        }
        Some(Spot { block, span: None, range, selected })
    }

    /// Links inside a range: there are no links in links.
    fn links_in(&self, spot: &Spot) -> Vec<&Span> {
        let link = |s: &&Span| matches!(s.kind, SpanKind::Link(_, _, false)) && contains(&spot.range, &s.outer);
        self.spans(spot.block, spot.range.start).iter().filter(link).collect()
    }

    fn in_table(&self, spot: &Spot) -> bool {
        spot.block.is_some_and(|b| matches!(self.blocks[b].kind, BlockKind::Table(_)))
    }

    /// `None`: the button is not available.
    pub fn form(&self, button: Button) -> Result<Option<Form>, TooHard> {
        self.done(self.form_now(button))
    }

    fn form_now(&self, button: Button) -> Option<Form> {
        if button == Button::Table {
            let [text, url] = NEW_TABLE.map(|n| n.to_string());
            return self.enabled(button).then_some(Form { text, url, existing: false, removable: false });
        }
        let spot = self.spot(button)?;
        let plain = |text: &str| if self.in_table(&spot) { text.replace("\\|", "|") } else { text.to_string() };
        let Some(span) = spot.span else {
            let mut text = String::new();
            let mut from = spot.range.start;
            if button == Button::Link {
                for link in self.links_in(&spot) {
                    text.push_str(&self.text[from..link.outer.start]);
                    text.push_str(&self.text[link.inner.clone()]);
                    from = link.outer.end;
                }
            }
            text.push_str(&self.text[from..spot.range.end]);
            return Some(Form { text: plain(&text), url: String::new(), existing: false, removable: false });
        };
        // The text may take several lines of a quote.
        let mut text = String::new();
        for line in self.line_at(span.inner.start)..=self.line_at(span.inner.end) {
            let part = &self.lines[line].text;
            let start = if part.start <= span.inner.start { span.inner.start } else { self.prefix(line).content };
            text += if text.is_empty() { "" } else { " " };
            text += self.text[start..part.end.min(span.inner.end).max(start)].trim_end_matches(['\r', '\n']);
        }
        let (url, removable) = match &span.kind {
            SpanKind::Link(url, _, auto) => (url, !auto),
            SpanKind::Image(url, _) => (url, false),
            _ => return None,
        };
        Some(Form { text: plain(&text), url: url.clone(), existing: true, removable })
    }

    /// Puts a link or an image in the document, or changes the one that is there. `None`: no address, or nothing new.
    pub fn insert(&self, button: Button, text: &str, url: &str) -> Result<Option<Change>, TooHard> {
        self.done(self.insert_now(button, text, url))
    }

    fn insert_now(&self, button: Button, text: &str, url: &str) -> Option<Change> {
        let form = self.form_now(button)?;
        let spot = self.spot(button)?;
        let url = url.trim();
        if url.is_empty() {
            return None;
        }
        let cell = |s: String| if self.in_table(&spot) { escape_pipes(&s) } else { s };
        let written =
            |text: &str| cell(label(if text.trim().is_empty() && button == Button::Link { url } else { text }));
        let close = |title: &str| {
            let title = if title.is_empty() {
                String::new()
            } else {
                format!(" \"{}\"", title.replace('\\', "\\\\").replace('"', "\\\""))
            };
            cell(format!("]({}{title})", destination(url)))
        };
        let open = if button == Button::Link { "[" } else { "![" };
        let mut ops = Ops::default();
        let mut selected = spot.selected.clone();
        // A new text of the link becomes selected if the old one was.
        let mut replaced = None;
        match spot.span {
            Some(Span { kind: SpanKind::Link(old, _, true), outer, .. }) => {
                if text == form.text && url == old {
                    return None;
                }
                let text = if text == form.text { url } else { text };
                ops.insert(outer.start, Side::Close, format!("{open}{}{}", written(text), close("")));
                ops.delete(outer.clone());
                selected = outer.end..outer.end;
            }
            Some(Span { kind: SpanKind::Link(old, title, _) | SpanKind::Image(old, title), outer, inner, .. }) => {
                if text != form.text {
                    let text = written(text);
                    replaced = Some((inner.start, 0, text.len()));
                    ops.insert(inner.start, Side::Close, text);
                    ops.delete(inner.clone());
                }
                if url != old {
                    ops.insert(inner.end, Side::Close, close(title));
                    ops.delete(inner.end..outer.end);
                }
            }
            _ => {
                let r = spot.range.clone();
                // `!` before a link would make an image of it.
                let bang = self.text[..r.start].ends_with('!') && !escaped(self.text, r.start - 1);
                if bang && button == Button::Link {
                    ops.insert(r.start - 1, Side::Close, "\\");
                }
                if text == form.text && written(text) == cell(form.text.clone()) && !r.is_empty() {
                    ops.insert(r.start, Side::Open, open);
                    ops.insert(r.end, Side::Close, close(""));
                    if button == Button::Link {
                        self.links_in(&spot).iter().flat_map(|s| s.marks()).for_each(|m| ops.delete(m));
                    }
                } else {
                    let text = written(text);
                    replaced = Some((r.start, open.len(), text.len()));
                    ops.insert(r.start, Side::Open, format!("{open}{text}{}", close("")));
                    ops.delete(r.clone());
                    if spot.selected.is_empty() {
                        selected = r.end..r.end;
                    }
                }
            }
        }
        match replaced.filter(|_| !spot.selected.is_empty()) {
            Some((at, open, len)) => {
                let start = ops.map()(at, Some(Side::Close)) + open;
                let selected = start..start + len;
                ops.finish_with(self, vec![selected])
            }
            None => ops.finish(self, &[selected]),
        }
    }

    /// "Remove link": only its text stays.
    pub fn unlink(&self) -> Result<Option<Change>, TooHard> {
        self.done(self.unlink_now())
    }

    fn unlink_now(&self) -> Option<Change> {
        self.form_now(Button::Link).filter(|f| f.removable)?;
        let spot = self.spot(Button::Link)?;
        let mut ops = Ops::default();
        spot.span?.marks().into_iter().for_each(|m| ops.delete(m));
        ops.finish(self, &[spot.selected])
    }
}

#[cfg(test)]
mod tests {
    use super::Style::*;
    use super::*;
    use crate::clock::took;
    use std::sync::{mpsc::channel, Arc, Mutex};
    use std::time::Duration;
    use Button::{CodeBlock, Heading, Image, Link, Quote, Rule};

    const BOLD: Button = Button::Style(Bold);
    const ITALIC: Button = Button::Style(Italic);
    const STRIKE: Button = Button::Style(Strike);
    const HIGHLIGHTER: Button = Button::Style(Highlight);
    const CODE: Button = Button::Style(Code);

    /// `¦` is a cursor, `‹` and `›` are the ends of a selected text.
    fn read(marked: &str) -> (String, Vec<Range16>) {
        let (mut text, mut at, mut start, mut selection) = (String::new(), 0, 0, Vec::new());
        for c in marked.chars() {
            match c {
                '¦' => selection.push(Range16::new(at, 0)),
                '‹' => start = at,
                '›' => selection.push(Range16::new(start, at - start)),
                c => {
                    text.push(c);
                    at += c.len_utf16() as u32;
                }
            }
        }
        (text, selection)
    }

    fn write(text: &str, selection: &[Range16]) -> String {
        assert!(selection.windows(2).all(|s| s[0].end() <= s[1].start), "{text:?} {selection:?}");
        let units: Vec<u16> = text.encode_utf16().collect();
        let mut out = String::new();
        let mut from = 0;
        let mut put = |at: u32, mark: &str| {
            out += &String::from_utf16(&units[from..at as usize]).unwrap();
            out += mark;
            from = at as usize;
        };
        for s in selection {
            if s.is_empty() {
                put(s.start, "¦");
            } else {
                put(s.start, "‹");
                put(s.end(), "›");
            }
        }
        put(units.len() as u32, "");
        out
    }

    fn apply(text: &str, change: &Change) -> String {
        let mut units: Vec<u16> = text.encode_utf16().collect();
        let mut end = units.len();
        for e in change.edits.iter().rev() {
            assert!(e.range.end() as usize <= end, "{change:?}");
            end = e.range.start as usize;
            units.splice(e.range.start as usize..e.range.end() as usize, e.text.encode_utf16());
        }
        String::from_utf16(&units).unwrap()
    }

    fn changed(marked: &str, action: impl Fn(&Page) -> Result<Option<Change>, TooHard>) -> Option<String> {
        let (text, selection) = read(marked);
        let change = action(&Page::new(&text, &selection)).unwrap()?;
        Some(write(&apply(&text, &change), &change.selection))
    }

    /// The same with every kind of line break.
    fn check(action: impl Fn(&Page) -> Result<Option<Change>, TooHard>, before: &str, after: &str) {
        for eol in ["\n", "\r", "\r\n"] {
            let got = changed(&before.replace('\n', eol), &action);
            // A single line has nothing to take the line break from.
            let new = if before.contains('\n') { eol } else { "\n" };
            assert_eq!(got, Some(after.replace('\n', new)), "{before:?} with {eol:?}");
        }
    }

    fn press(button: Button, before: &str, after: &str) {
        check(|p| p.press(button), before, after);
    }

    /// There and back.
    fn toggle(button: Button, off: &str, on: &str) {
        press(button, off, on);
        press(button, on, off);
        assert!(!is_pressed(button, off) && is_pressed(button, on), "{off:?}");
    }

    fn is_pressed(button: Button, marked: &str) -> bool {
        let (text, selection) = read(marked);
        Page::new(&text, &selection).pressed(button)
    }

    fn is_enabled(button: Button, marked: &str) -> bool {
        let (text, selection) = read(marked);
        Page::new(&text, &selection).enabled(button)
    }

    const STYLES: [(Button, &str); 5] = [(BOLD, "**"), (ITALIC, "*"), (STRIKE, "~~"), (HIGHLIGHTER, "=="), (CODE, "`")];

    // ---- FR-W14, the row of bold, italic, strikethrough and code -------------------------------------------

    /// AC-W3.
    #[test]
    fn style_without_selection() {
        for (button, m) in STYLES {
            press(button, "а сло¦во б", &format!("а {m}сло¦во{m} б"));
            press(button, "¦слово", &format!("{m}¦слово{m}"));
            press(button, "слово¦", &format!("{m}слово¦{m}"));
            press(button, "¦", &format!("{m}¦{m}"));
            press(button, "а\n\n¦\n\nб", &format!("а\n\n{m}¦{m}\n\nб"));
            press(button, "слово ¦", &format!("слово {m}¦{m}"));
            press(button, "¦😀", &format!("{m}¦{m}😀"));
            press(button, &format!("{m}¦{m}😀"), "¦😀");
            press(button, "😀 ¦ 😀", &format!("😀 {m}¦{m} 😀"));
            press(button, "- ¦", &format!("- {m}¦{m}"));
            press(button, "-¦", &format!("- {m}¦{m}"));
            press(button, "¦> - а", &format!("¦> - {m}а{m}"));
        }
    }

    /// AC-W2.
    #[test]
    fn style_with_selection() {
        for (button, m) in STYLES {
            press(button, "‹слово ›", &format!("‹{m}слово{m} ›").replacen(&format!("‹{m}"), &format!("{m}‹"), 1));
            press(button, "а‹ 😀 б ›в", &format!("а‹ {m}😀 б{m} ›в"));
            press(button, "а ‹б› в", &format!("а {m}‹б›{m} в"));
        }
    }

    /// AC-W2, the second press.
    #[test]
    fn style_again() {
        for (button, m) in STYLES {
            for before in
                ["‹слово ›", "‹ слово›", "‹😀 слово›", "а ‹б› в", "а ¦ в", "¦", "- ¦", "> - ¦", "сло¦во", "сл‹ов›о"]
            {
                let once = changed(before, |p| p.press(button)).unwrap();
                assert!(is_pressed(button, &once) && !is_pressed(button, before), "{once:?}");
                press(button, &once, before);
            }
            press(button, &format!("а {m}б в¦ г{m}"), "а б в¦ г");
            press(button, &format!("а ‹{m}б{m}›"), "а ‹б›");
            press(button, &format!("‹а {m}б{m}›"), &format!("{m}‹а б›{m}"));
        }
        // The other marks of the same style.
        press(BOLD, "__‹а›__", "‹а›");
        press(ITALIC, "_а¦_", "а¦");
        press(BOLD, "‹**а** __б__›", "‹а б›");
        // The parser does not read marks between a punctuation character and a letter, but they are removed too.
        toggle(BOLD, "а‹«б»›в", "а**‹«б»›**в");
        // Only the selected part.
        press(BOLD, "**а ‹б› в**", "**а** ‹б› **в**");
        press(BOLD, "__а‹б›в__", "**а**‹б›**в**");
        press(CODE, "`а ‹б›`", "`а` ‹б›");
    }

    /// AC-W4.
    #[test]
    fn style_of_several_lines() {
        for (button, m) in STYLES {
            press(button, "‹- a\n\nb›", &format!("‹- {m}a{m}\n\n{m}b›{m}"));
            press(button, &format!("‹- {m}a{m}\n\n{m}b{m}›"), "‹- a\n\nb›");
            press(
                button,
                "‹# а\n> б\n>\n> 1. в\n- [ ] г\n  - 😀 д\n›",
                &format!("‹# {m}а{m}\n> {m}б{m}\n>\n> 1. {m}в{m}\n- [ ] {m}г{m}\n  - {m}😀 д{m}\n›"),
            );
            press(button, "а ‹б\nв› г", &format!("а {m}‹б{m}\n{m}в›{m} г"));
        }
        // Some of it is already bold.
        press(BOLD, "‹- **a**\n- b›", "‹- **a**\n- **b›**");
        // What has no text to format stays.
        press(BOLD, "‹а\n\n---\n\n```\nб\n```\n\nв\n===›", "**‹а**\n\n---\n\n```\nб\n```\n\n**в**\n===›");
        press(BOLD, "‹|а|б в|\n|-|-|\n|1||›", "‹|**а**|**б в**|\n|-|-|\n|**1**||›");
    }

    // ---- Indexes ---------------------------------------------------------------------------------------------

    /// No button breaks the marks of an index.
    #[test]
    fn styles_and_indexes() {
        for (button, m) in [(BOLD, "**"), (ITALIC, "*")] {
            toggle(button, "H~‹2›~O", &format!("H~{m}‹2›{m}~O"));
            toggle(button, "H~2¦~O", &format!("H~{m}2¦{m}~O"));
            toggle(button, "x^1‹0›^", &format!("x^1{m}‹0›{m}^"));
            toggle(button, "‹H~2~O›", &format!("{m}‹H~2~O›{m}"));
            press(button, "‹H~2›~O", &format!("{m}‹H~2›~{m}O"));
            press(button, "H‹~2~›O", &format!("H{m}‹~2~›{m}O"));
            // The parser does not read the mark between `^` and a letter.
            press(button, "x‹^2^›y", &format!("{m}x‹^2^›y{m}"));
            press(button, "‹x^2^›y^3^ z", &format!("{m}‹x^2^›y{m}^3^ z"));
            press(button, "‹x^2^›, z", &format!("{m}‹x^2^›{m}, z"));
            press(button, &format!("{m}x^2^‹y› z{m}"), &format!("x^2^‹y› {m}z{m}"));
            press(button, &format!("{m}а H~‹2~O›{m}"), &format!("{m}а H{m}~‹2~O›"));
        }
        toggle(STRIKE, "‹H~2~O›", "~~‹H~2~O›~~");
        toggle(STRIKE, "x^‹2›^", "x^~~‹2›~~^");
        press(STRIKE, "‹H›~2~O", "~~‹H›~2~O~~");
        press(STRIKE, "H~‹2›~O", "~~H~‹2›~O~~");
        press(HIGHLIGHTER, "H~‹2›~O", "H~==‹2›==~O");
        press(HIGHLIGHTER, "‹H~2~O, x^2^›", "==‹H~2~O, x^2^›==");
        press(CODE, "‹H~2~O›", "`‹H~2~O›`");
        press(CODE, "H~‹2›~O", "H~`‹2›`~O");
        // Three `~` in a row are not marks.
        for marked in ["‹а~2~›", "а~‹2›~", "~‹а›~"] {
            let (text, selection) = read(marked);
            assert_eq!(Page::new(&text, &selection).press(STRIKE), Err(TooHard), "{marked}");
        }
    }

    /// Every selection in words with indexes: a press works, or changes nothing.
    #[test]
    fn every_part_of_a_word_with_indexes() {
        for text in [
            "аб x^10^y^2^z вг",
            "C~6~H~12~O~6~",
            "**аб x^2^y** H~2~O",
            "*x^2^ y* **б~3~в** г",
            "x^23^ а**б^4^**",
            "~~H~2~O б^3^~~ в",
            "x^2^~3~ y^2^, z^я^",
        ] {
            let ends: Vec<usize> = text.char_indices().map(|c| c.0).chain([text.len()]).collect();
            let units = |i: usize| znotes_plugin::utf16_len(&text[..i]);
            let all = ends.iter().flat_map(|a| ends.iter().filter(move |b| *b > a).map(move |b| (*a, *b)));
            for (a, b) in all {
                let selection = [Range16::new(units(a), units(b) - units(a))];
                let page = Page::new(text, &selection);
                for button in [BOLD, ITALIC, STRIKE] {
                    let marked = write(text, &selection);
                    let Ok(change) = page.press(button) else {
                        // `~~` has no place next to `~`.
                        assert!(button == STRIKE && ["6~", "3~"].iter().any(|t| text.contains(t)), "{marked}");
                        continue;
                    };
                    let Some(change) = change else { continue };
                    let new = apply(text, &change);
                    let after = Page::new(&new, &change.selection);
                    let shown = write(&new, &change.selection);
                    assert_ne!(after.pressed(button), page.pressed(button), "{button:?} {marked} {shown}");
                    assert_eq!(after.kept(), page.kept(), "{button:?} {marked} {shown}");
                }
            }
        }
    }

    // ---- Highlight ---------------------------------------------------------------------------------------------

    /// `==` between letters is read only around a part of one word.
    #[test]
    fn highlight_of_parts_of_words() {
        press(HIGHLIGHTER, "сл‹ово дру›гое", "==сл‹ово дру›гое==");
        press(HIGHLIGHTER, "==сл‹ово дру›гое==", "сл‹ово дру›гое");
        press(HIGHLIGHTER, "сл‹ово, ›другое", "сл==‹ово,== ›другое");
        press(HIGHLIGHTER, "а ‹б в›г", "а ==‹б в›==г");
        toggle(HIGHLIGHTER, "сл‹ов›о", "сл==‹ов›==о");
        // The rest of a highlight keeps only what can be read.
        press(HIGHLIGHTER, "==а, б‹в›==", "==а, б==‹в›");
        press(HIGHLIGHTER, "г==а, б‹в›==", "г==а,== б‹в›");
        for before in ["а ‹б›=в", "а=‹б›", "‹а=›б", "а‹=б›", "‹а› б==в"] {
            let after = changed(before, |p| p.press(HIGHLIGHTER)).unwrap();
            assert!(is_pressed(HIGHLIGHTER, &after), "{before} {after}");
        }
    }

    /// Each of two selections could be highlighted alone, but they become one, and `==` would be between letters.
    /// A highlight next to a letter, taken off a word after a character of several bytes: as after an ASCII one.
    #[test]
    fn highlight_next_to_a_letter_after_wide_characters() {
        // `¤` is the character, the other one is its ASCII pair.
        for text in ["x==y ¤‹word›== z", "x==y ¤‹word›¤== z", "==it¤‹s›==x", "==a¤‹b›==c", "==а¤‹б›== в", "г==а¤‹б›=="]
        {
            for (wide, ascii) in [('«', '"'), ('—', '-'), ('“', '"'), ('’', '\''), ('\u{a0}', ' ')] {
                // The plugin may refuse to change such a text: then for both.
                let after = |c: char| {
                    let (text, selection) = read(&text.replace('¤', &c.to_string()));
                    let change = Page::new(&text, &selection).press(HIGHLIGHTER);
                    change.map(|change| change.map(|c| write(&apply(&text, &c), &c.selection)))
                };
                let got = after(wide).map(|t| t.map(|t| t.replace(wide, &ascii.to_string())));
                assert_eq!(got, after(ascii), "{wide:?} {text}");
            }
        }
    }

    #[test]
    fn highlight_of_selections_that_meet() {
        press(HIGHLIGHTER, "H‹~2~ x^1›‹0^ C~6›~H", "==H‹~2~ x^1›‹0^ C~6›~H==");
        press(
            HIGHLIGHTER,
            "> C~6~H‹~12~O~6~ x^›1‹0^y^2^z **y^я^ б** *ж з* C~6›~H~12~O~6~ _ю_ **д е** ",
            "> C~6~==H‹~12~O~6~ x^›1‹0^y^2^z **y^я^ б** *ж з* C~6›~H==~12~O~6~ _ю_ **д е** ",
        );
    }

    /// The parser would highlight a part of it, and the next press would take `==` out of the text.
    #[test]
    fn highlight_of_a_comparison() {
        for marked in [
            "‹x==1›",
            "‹a==b and c==d›",
            "‹f(x)==1›",
            "¦a==b",
            "x==‹1 да y›==2",
            "x=¦=1",
            "f(x)¦==1",
            "a ==¦ b",
            "if ‹x==1 and y› z",
            "а ‹б›\n\n‹x==1›",
            "|‹x==1›|\n|-|",
            // `==O==` would not be read.
            "x==1 ==C~‹6~H~12~›O==~6~ x==1",
        ] {
            let (text, selection) = read(marked);
            let page = Page::new(&text, &selection);
            assert!(page.press(HIGHLIGHTER).is_err(), "{marked}");
            assert!(page.press(BOLD).is_ok(), "the other buttons work: {marked}");
        }
        // Here it is not read as a mark.
        toggle(HIGHLIGHTER, "‹x == 1›", "==‹x == 1›==");
        toggle(HIGHLIGHTER, "‹`x==1` да›", "==‹`x==1` да›==");
        toggle(HIGHLIGHTER, "x==1 ‹да›", "x==1 ==‹да›==");
    }

    /// `====` under a text is a heading with a line under it for the parser.
    #[test]
    fn empty_highlight_under_a_text() {
        toggle(HIGHLIGHTER, "а\n¦", "а\n==¦==");
        toggle(HIGHLIGHTER, "> а\n> ¦", "> а\n> ==¦==");
        for text in ["а\n===¦===", "а\n=¦===", "а\n¦====", "а\n=¦="] {
            assert!(!is_pressed(HIGHLIGHTER, text) && !is_enabled(HIGHLIGHTER, text), "{text}");
        }
    }

    #[test]
    fn highlight_everywhere() {
        press(HIGHLIGHTER, "|‹а б›|\n|-|", "|==‹а б›==|\n|-|");
        press(HIGHLIGHTER, "# ‹а б›", "# ==‹а б›==");
        press(HIGHLIGHTER, "[‹а› б](u)", "[==‹а›== б](u)");
        press(HIGHLIGHTER, "‹а **б› в**", "==‹а== **==б›== в**");
        press(BOLD, "==‹а›==", "==**‹а›**==");
        // Comparisons are not touched.
        press(HIGHLIGHTER, "a==b and c==d ‹е›", "a==b and c==d ==‹е›==");
    }

    /// An emoji is one sign: a style takes all of it.
    #[test]
    fn styles_and_emoji() {
        press(BOLD, ":te¦nt:", "**:te¦nt:**");
        press(BOLD, "а :cat:¦", "а **:cat:¦**");
        press(ITALIC, "¦**:cat:** б", "¦***:cat:*** б");
        press(BOLD, ":te‹nt›: б", "**:te‹nt›:** б");
        press(BOLD, "‹а :c›at:", "**‹а :c›at:**");
        press(BOLD, "**‹:cat:›**", "‹:cat:›");
        press(BOLD, "**:ca¦t:**", ":ca¦t:");
        press(HIGHLIGHTER, "‹:cat:›", "==‹:cat:›==");
        // Without its marks it would be the text `a:cat:`.
        let selection = [Range16::new(1, 1)];
        assert!(Page::new("*a*:cat:", &selection).press(ITALIC).is_err());
    }

    // ---- Definition lists --------------------------------------------------------------------------------------

    /// Marks go around the text, not around the marker.
    #[test]
    fn styles_in_a_definition() {
        for (button, m) in STYLES {
            press(button, "‹а\n: б\n\n  в\n:   г›", &format!("{m}‹а{m}\n: {m}б{m}\n\n  {m}в{m}\n:   {m}г›{m}"));
            press(button, "а\n¦: б", &format!("а\n¦: {m}б{m}"));
            press(button, "а\n:¦", &format!("а\n: {m}¦{m}"));
            press(button, "а\n: - ‹б›", &format!("а\n: - {m}‹б›{m}"));
        }
        press(Heading(2), "а\n: б¦", "а\n## б¦");
        press(Quote, "а\n: б\n\n  в¦", "а\n: б\n\n  > в¦");
        press(CodeBlock, "а\n: б\n\n  в¦", "а\n: б\n\n  ```\n  в¦\n  ```");
    }

    #[test]
    fn styles_and_footnotes() {
        for (button, m) in STYLES {
            press(button, "‹а[^1] б›\n\n[^1]: в", &format!("{m}‹а[^1] б›{m}\n\n[^1]: в"));
            press(button, "а[^1]\n\n[^1]: ‹в\n\n    г›", &format!("а[^1]\n\n[^1]: {m}‹в{m}\n\n    {m}г›{m}"));
            // All of a reference or nothing of it.
            press(button, "а [^‹имя›] б\n\n[^имя]: в", &format!("а {m}[^‹имя›]{m} б\n\n[^имя]: в"));
            // `**` between a letter and `[` is not a mark: the word goes with the footnote.
            if button != CODE {
                press(button, "а сло‹[^1]› б\n\n[^1]: в", &format!("а {m}сло‹[^1]›{m} б\n\n[^1]: в"));
            }
            press(button, "[^1]:¦", &format!("[^1]: {m}¦{m}"));
        }
    }

    /// The name of a footnote stays, and what is in it stays in it.
    #[test]
    fn blocks_in_a_footnote() {
        toggle(Heading(2), "[^1]: а¦", "[^1]: ## а¦");
        press(Heading(2), "[^1]: - а¦", "[^1]: ## а¦");
        press(Heading(2), "‹[^1]: а\n\n    б›", "‹[^1]: ## а\n\n    ## б›");
        press(Heading(2), "[^1]: ‹- а\n      - б›", "[^1]: ‹## а\n    ## б›");
        press(Heading(2), "[^1]: а\n\n    - б¦", "[^1]: а\n\n    ## б¦");
        press(Heading(0), "# [^1]: а¦", "\\[^1]: а¦");
        for name in ["1", "имя", "long-name"] {
            let note = format!("[^{name}]: а\n\n");
            press(Quote, &format!("{note}    б¦"), &format!("{note}    > б¦"));
            toggle(CodeBlock, &format!("{note}    б¦"), &format!("{note}    ```\n    б¦\n    ```"));
            press(CodeBlock, &format!("[^{name}]: ¦"), &format!("[^{name}]: ```\n    ¦\n    ```"));
            press(CodeBlock, &format!("[^{name}]: ```\n      б¦\n    ```"), &format!("[^{name}]:   б¦"));
        }
    }

    /// `{#name}` is not a text to be formatted, and stays with the heading.
    #[test]
    fn names_of_headings() {
        for (button, m) in STYLES {
            press(button, "‹# а б {#id}›", &format!("‹# {m}а б{m} {{#id}}›"));
            press(button, "‹а б {#id}\n===›", &format!("{m}‹а б{m} {{#id}}\n===›"));
            press(button, "# аб {#i¦d} #", &format!("# {m}аб{m} {{#i¦d}} #"));
            assert_eq!(changed("# а {#‹id›}", |p| p.press(button)), None);
        }
        toggle(Heading(2), "а {#id}¦", "## а {#id}¦");
        press(Heading(2), "## а¦ {#id} ##", "а¦ {#id}");
        press(Heading(3), "а\nб¦ {#id}\n---", "### а б¦ {#id}");
    }

    /// The text of a former heading does not become a term.
    #[test]
    fn heading_above_a_definition() {
        for (on, off) in [
            ("## а¦\n: б", "а¦\n\\: б"),
            ("## а¦\n\n: б", "а¦\n\n\\: б"),
            ("а¦\n---\n: б\nв", "а¦\n\\: б\nв"),
            // The line below is a term itself, and stays one.
            ("## а¦\n: б\n: в", "а¦\n\n\\: б\n: в"),
            ("## а¦\n: б\n\n: в", "а¦\n\n\\: б\n\n: в"),
            ("> ## а¦\n> :\tб", "> а¦\n> \\:\tб"),
            ("- ## а¦\n  : б", "- а¦\n  \\: б"),
            ("‹## а\n## б›\n: в", "‹а\nб›\n\\: в"),
            ("‹## а\n## : б›", "‹а\n\\: б›"),
            // The term below keeps its definition.
            ("## а¦\nб\n: в", "а¦\n\nб\n: в"),
        ] {
            press(Heading(0), on, off);
            assert!(is_pressed(Heading(0), off), "{off}");
            assert_eq!(changed(off, |p| p.press(Heading(0))), None, "{off}");
        }
        for text in ["а¦\n: б", "‹а\n: б›"] {
            assert_eq!(changed(text, |p| p.press(Heading(0))), None, "{text}");
        }
    }

    // ---- FR-W14, the row of headings -----------------------------------------------------------------------

    #[test]
    fn heading_without_selection() {
        for level in 1..=6 {
            let mark = "#".repeat(level);
            press(Heading(level as u8), "а\nсло¦во 😀\nб", &format!("а\n{mark} сло¦во 😀\nб"));
        }
        press(Heading(2), "¦", "## ¦");
        press(Heading(2), "- ¦", "## ¦");
        press(Heading(2), "¦а", "## ¦а");
    }

    #[test]
    fn heading_with_selection() {
        press(Heading(1), "‹слово›", "# ‹слово›");
        press(Heading(1), "а ‹б в› г", "# а ‹б в› г");
        press(Heading(3), "а ‹б\nв› г", "### а ‹б\n### в› г");
    }

    /// AC-W5.
    #[test]
    fn heading_again() {
        press(Heading(2), "## A¦", "A¦");
        press(Heading(3), "A¦", "### A¦");
        press(Heading(3), "## A¦", "### A¦");
        press(Heading(0), "## A¦", "A¦");
        press(Heading(4), "## A ##¦", "#### A¦");
        press(Heading(2), "## A¦ ##", "A¦");
        press(Heading(2), "- ## A¦", "- A¦");
        press(Heading(2), "За¦головок\n===\nб", "## За¦головок\nб");
        press(Heading(1), "За¦головок\n===", "За¦головок");
        press(Heading(2), "а\nб\n---¦", "а\nб¦");
        press(Heading(3), "> а\n> б¦\n> ===", "> ### а б¦");
        press(Heading(1), "‹# а\n## б›", "‹# а\n# б›");
        toggle(Heading(1), "‹а\nб›", "# ‹а\n# б›");
        assert_eq!(changed("а¦", |p| p.press(Heading(0))), None);
        assert!(is_pressed(Heading(0), "а¦") && !is_pressed(Heading(0), "# а¦"));
    }

    #[test]
    fn heading_of_several_lines() {
        press(Heading(2), "‹а\n\n- б\n> в\n> 1. г\n- [x] д›", "## ‹а\n\n## б\n> ## в\n> ## г\n## д›");
        // Nested items without their parents.
        press(Heading(1), "‹- а\n  - б\n    - в\n\n      г›", "‹# а\n# б\n# в\n\n# г›");
        press(Heading(1), "- а\n\n  б¦", "- а\n\n  # б¦");
        press(Heading(1), "‹а\n\n```\nб\n```\n---\n|в|\n|-|›", "# ‹а\n\n```\nб\n```\n---\n|в|\n|-|›");
    }

    // ---- FR-W14, the row of quotes -------------------------------------------------------------------------

    #[test]
    fn quote_without_selection() {
        press(Quote, "а\n\nсло¦во 😀\n\nб", "а\n\n> сло¦во 😀\n\nб");
        press(Quote, "¦", "> ¦");
        press(Quote, "- а¦", "> - а¦");
        press(Quote, "- а\n  - б¦", "- а\n  > - б¦");
    }

    #[test]
    fn quote_with_selection() {
        press(Quote, "‹а\n\n\nб›", "> ‹а\n>\n>\n> б›");
        press(Quote, "‹\nа\n›б", "‹\n> а\n›б");
        press(Quote, "|а|\n|-|\n|1|\n\n‹б›", "|а|\n|-|\n|1|\n\n> ‹б›");
        press(Quote, "‹а\n\n|б|›\n|-|\n|1|", "> ‹а\n>\n> |б|›\n> |-|\n> |1|");
    }

    #[test]
    fn quote_again() {
        toggle(Quote, "‹а\n\nб›", "> ‹а\n>\n> б›");
        toggle(Quote, "‹а›", "> ‹а›");
        press(Quote, "> > а¦", "> а¦");
        press(Quote, ">а¦", "а¦");
        press(Quote, "- > а¦", "- а¦");
        // Not a half of a paragraph: the rest would keep it in the quote.
        press(Quote, "> а\n> б¦\n>\n> в", "а\nб¦\n>\n> в");
    }

    /// An alert is a quote; its first line is not Markdown.
    #[test]
    fn alerts() {
        for text in ["> [!NOTE¦]\n> а", "> [!note]\n> а¦", "- > [!TIP] б¦", "‹> [!TIP]\n>\n> а›"] {
            let (text, selection) = read(text);
            assert!(Page::new(&text, &selection).pressed(Quote), "{text:?}");
        }
        toggle(Quote, "‹[!NOTE]\n\nа›", "> ‹[!NOTE]\n>\n> а›");
        press(Quote, "> [!NOTE]\n> а\n>\n> б¦", "> [!NOTE]\n> а\n>\nб¦");
        for text in ["> [!NOTE¦]\n> а", "> ‹[!NOTE]›", "> [!NOTE] сло¦во", "> [!NOTE] ‹слово›\n> а"]
        {
            let (text, selection) = read(text);
            let page = Page::new(&text, &selection);
            for button in [BOLD, ITALIC, STRIKE, CODE, HIGHLIGHTER, Link, Image, Heading(0), Heading(2)] {
                assert!(!page.enabled(button), "{button:?} {text:?}");
                assert_eq!(page.press(button).unwrap().map(|c| c.edits), None, "{button:?} {text:?}");
            }
        }
        // The rest of the selection is formatted.
        press(BOLD, "> ‹[!NOTE] б\n> а›", "> ‹[!NOTE] б\n> **а›**");
        press(Heading(1), "> ‹[!NOTE] б\n> а›", "> ‹[!NOTE] б\n> # а›");
        press(BOLD, "> [!NOTE]\n> а¦", "> [!NOTE]\n> **а¦**");
    }

    #[test]
    fn quote_of_several_lines() {
        press(Quote, "‹# а\n- б\n  - в\n\n```\nг\n```›", "> ‹# а\n> - б\n>   - в\n>\n> ```\n> г\n> ```›");
        // One level, although a part has it.
        press(Quote, "‹> а\n\nб›", "‹> а\n>\n> б›");
    }

    // ---- FR-W14, the row of code blocks --------------------------------------------------------------------

    #[test]
    fn code_block_without_selection() {
        press(CodeBlock, "¦", "```\n¦\n```");
        press(CodeBlock, "а\n¦\nб", "а\n```\n¦\n```\nб");
        press(CodeBlock, "а\nсло¦во 😀\nб", "а\n```\nсло¦во 😀\n```\nб");
        press(CodeBlock, "> ¦", "> ```\n> ¦\n> ```");
        press(CodeBlock, "- ¦", "- ```\n  ¦\n  ```");
        press(CodeBlock, "- а\n\n  б¦", "- а\n\n  ```\n  б¦\n  ```");
    }

    #[test]
    fn code_block_with_selection() {
        press(CodeBlock, "а ‹б› в", "```\nа ‹б› в\n```");
        // FR-W15.
        press(CodeBlock, "‹```\nа\n```\nб›", "````\n‹```\nа\n```\nб›\n````");
        press(CodeBlock, "‹а ```` б›", "`````\n‹а ```` б›\n`````");
    }

    #[test]
    fn code_block_again() {
        for off in ["¦", "¦а", "‹а\n\n    б›", "> ¦", "- ¦", "> а¦", "- а¦\n- б", "- а\n\n  ‹б\n  в›"]
        {
            let on = changed(off, |p| p.press(CodeBlock)).unwrap();
            toggle(CodeBlock, off, &on);
        }
        press(CodeBlock, "~~~ rust\nа¦\nб\n~~~\nв", "а¦\nб\nв");
        press(CodeBlock, "> ```\n>  а¦\n>\n> б\n> ```", ">  а¦\n>\n> б");
        press(CodeBlock, "- ```\n  а¦\n  ```\n- б", "- а¦\n- б");
        press(CodeBlock, "```\nа¦", "а¦");
        press(CodeBlock, "а\n\n    б¦\n      в", "а\n\nб¦\n  в");
        press(CodeBlock, "‹```\nа\n```\n\n```\nб\n```›", "‹а\n\nб›");
    }

    #[test]
    fn code_block_of_several_lines() {
        press(CodeBlock, "‹# а\n\n- б\n> в›\nг", "```\n‹# а\n\n- б\n> в›\n```\nг");
    }

    /// The parser skips one U+FEFF at the start of the text: it stays first, and it is not a column.
    #[test]
    fn code_block_after_byte_order_mark() {
        // One mark, then tabs: the code is indented, and the button takes four columns of it away.
        press(CodeBlock, "\u{feff}\tа¦", "\u{feff}а¦");
        press(CodeBlock, "\u{feff}\t\tа¦", "\u{feff}\tа¦");
        press(CodeBlock, "\u{feff}\t\t\tа¦\n\t\t\tб", "\u{feff}\t\tа¦\n\t\tб");
        press(CodeBlock, "\u{feff}  \tа¦", "\u{feff}а¦");
        press(CodeBlock, "\u{feff}    а¦\n    б", "\u{feff}а¦\nб");
        press(CodeBlock, "\u{feff}```\n а¦\n```", "\u{feff} а¦");
        // Text: the button puts it in a block, after the first mark. The other marks are a part of the text.
        for marks in ["\u{feff}", "\u{feff}\u{feff}\u{feff}"] {
            let rest = &marks['\u{feff}'.len_utf8()..];
            for tabs in ["", "\t", "\t\t"] {
                // One mark and a tab make a block already, see above.
                if rest.is_empty() && !tabs.is_empty() {
                    continue;
                }
                let off = format!("{marks}{tabs}а¦");
                let first = '\u{feff}';
                toggle(CodeBlock, &off, &format!("{first}```\n{rest}{tabs}а¦\n```"));
            }
        }
        toggle(CodeBlock, "\u{feff}¦", "\u{feff}```\n¦\n```");
    }

    /// Every cursor in the first line: the button works, and the first U+FEFF stays.
    #[test]
    fn code_block_at_every_place_after_byte_order_marks() {
        for marks in 1..=3 {
            for rest in ["", "а", "\tа", "\t\tа", "\t\t\t\tа", "  \tа", " \t а", "> \t\tа", "- \t\tа"] {
                let text = "\u{feff}".repeat(marks) + rest;
                for at in 0..=text.encode_utf16().count() as u32 {
                    let page = Page::new(&text, &[Range16::new(at, 0)]);
                    let Some(change) = page.press(CodeBlock).unwrap() else { continue };
                    let new = apply(&text, &change);
                    assert!(new.starts_with('\u{feff}'), "{text:?} {at} {new:?}");
                    assert_eq!(new.matches('\u{feff}').count(), marks, "{text:?} {at} {new:?}");
                }
            }
        }
    }

    // ---- FR-W14, the row of links --------------------------------------------------------------------------

    fn link(text: &'static str, url: &'static str) -> impl Fn(&Page) -> Result<Option<Change>, TooHard> {
        move |p| p.insert(Link, text, url)
    }

    fn image(text: &'static str, url: &'static str) -> impl Fn(&Page) -> Result<Option<Change>, TooHard> {
        move |p| p.insert(Image, text, url)
    }

    fn form(button: Button, marked: &str) -> Option<(String, String, bool, bool)> {
        let (text, selection) = read(marked);
        Page::new(&text, &selection).form(button).unwrap().map(|f| (f.text, f.url, f.existing, f.removable))
    }

    fn new(text: &str) -> Option<(String, String, bool, bool)> {
        Some((text.into(), String::new(), false, false))
    }

    fn old(text: &str, url: &str) -> Option<(String, String, bool, bool)> {
        Some((text.into(), url.into(), true, true))
    }

    #[test]
    fn link_without_selection() {
        assert_eq!(form(Link, "а сло¦во 😀"), new("слово"));
        check(link("слово", "u"), "а сло¦во 😀", "а [сло¦во](u) 😀");
        check(link("другое", "u"), "а сло¦во 😀", "а [другое](u)¦ 😀");
        assert_eq!(form(Link, "а ¦ б"), new(""));
        check(link("т", "u"), "а ¦ б", "а [т](u)¦ б");
        check(link("", "http://x.y"), "¦", "[http://x.y](http://x.y)¦");
        assert_eq!(changed("а¦", link("а", " ")), None);
        check(link("а", "u"), "ой!а¦", "ой\\![а¦](u)");
    }

    #[test]
    fn link_with_selection() {
        assert_eq!(form(Link, "‹ два 😀 ›слова"), new("два 😀"));
        check(link("два 😀", "u"), "‹ два 😀 ›слова", " [‹два 😀›](u) слова");
        check(link("три", "u"), "‹ два 😀 ›слова", " [‹три›](u) слова");
        assert_eq!(form(Link, "‹а **б› в**"), new("а **б в**"));
        check(link("а **б в**", "u"), "‹а **б› в**", "[‹а **б› в**](u)");
        // A link inside would not let the new one be a link.
        assert_eq!(form(Link, "‹а [б](v) в›"), new("а б в"));
        check(link("а б в", "u"), "‹а [б](v) в›", "[‹а б в›](u)");
        check(link("а]б", "u"), "‹а]б›", "[‹а\\]б›](u)");
        check(link("а|б", "u|v"), "|‹а\\|б›|\n|-|", "|[‹а\\|б›](u\\|v)|\n|-|");
    }

    #[test]
    fn link_again() {
        assert_eq!(form(Link, "[сло¦во](u \"т\")"), old("слово", "u"));
        assert_eq!(form(Link, "[слово](¦u)"), old("слово", "u"));
        assert_eq!(form(Link, "[‹сло›во](u)"), old("слово", "u"));
        assert!(is_pressed(Link, "[сло¦во](u)") && !is_pressed(Link, "сло¦во [а](u)"));
        check(link("слово", "v"), "[сло¦во](u \"т\")", "[сло¦во](v \"т\")");
        check(link("имя", "u"), "[‹слово›](u \"т\")", "[‹имя›](u \"т\")");
        check(link("имя", "v"), "[сло¦во](u)", "[имя¦](v)");
        assert_eq!(changed("[сло¦во](u)", link("слово", "u")), None);
        check(link("а", "v"), "[а¦][б]\n\n[б]: u", "[а¦](v)\n\n[б]: u");
        check(link("а б", "v"), "> [а¦\n> б](u)", "> [а¦\n> б](v)");
        check(|p| p.unlink(), "я [**сло¦во**](u \"т\") 😀", "я **сло¦во** 😀");
        check(|p| p.unlink(), "[а¦][б]\n\n[б]: u", "а¦\n\n[б]: u");
        // A bare address.
        assert_eq!(form(Link, "http://a¦.b"), Some(("http://a.b".into(), "http://a.b".into(), true, false)));
        assert_eq!(changed("http://a¦.b", |p| p.unlink()), None);
        check(link("а", "http://a.b"), "<http://a¦.b> в", "[а](http://a.b)¦ в");
        check(link("http://a.b", "http://c.d"), "http://a¦.b в", "[http://c.d](http://c.d)¦ в");
    }

    #[test]
    fn link_of_several_lines() {
        for text in ["‹а\nб›", "‹а› ‹б›", "¦а ¦б"] {
            assert!(!is_enabled(Link, text) && form(Link, text).is_none(), "{text:?}");
            assert_eq!(changed(text, link("а", "u")), None);
        }
        assert!(is_enabled(Link, "‹а\n›б"));
    }

    // ---- FR-W14, the row of images -------------------------------------------------------------------------

    #[test]
    fn image_without_selection() {
        assert_eq!(form(Image, "слово ¦"), new(""));
        check(image("кот 😀", "а.png"), "слово ¦", "слово ![кот 😀](а.png)¦");
        check(image("", "а.png"), "¦", "![](а.png)¦");
        check(image("", "а.png"), "[а](¦u) б", "[а](u)![](а.png)¦ б");
    }

    #[test]
    fn image_with_selection() {
        assert_eq!(form(Image, "а ‹мой 😀› б"), new("мой 😀"));
        check(image("мой 😀", "u"), "а ‹мой 😀› б", "а ![‹мой 😀›](u) б");
        check(image("не мой", "u"), "а ‹мой 😀› б", "а ![‹не мой›](u) б");
    }

    #[test]
    fn image_again() {
        assert_eq!(form(Image, "![ко¦т](u \"т\")"), Some(("кот".into(), "u".into(), true, false)));
        assert!(is_pressed(Image, "![ко¦т](u)") && !is_pressed(Link, "![ко¦т](u)"));
        check(image("кот", "v"), "![ко¦т](u \"т\")", "![ко¦т](v \"т\")");
        check(image("пёс", "u"), "[![‹кот›](u)](w)", "[![‹пёс›](u)](w)");
    }

    #[test]
    fn image_of_several_lines() {
        for text in ["‹а\nб›", "‹а› ‹б›", "¦а ¦б"] {
            assert!(!is_enabled(Image, text) && form(Image, text).is_none(), "{text:?}");
        }
    }

    // ---- FR-W14, the row of rules --------------------------------------------------------------------------

    #[test]
    fn rule_without_selection() {
        press(Rule, "а¦\nб\nв", "а¦\nб\nв\n\n---\n");
        press(Rule, "а¦ 😀\n\nв", "а¦ 😀\n\n---\n\nв");
        press(Rule, "# а¦\nв", "# а¦\n\n---\n\nв");
        press(Rule, "- а¦\n- б\n\n  в\n\n\nг", "- а¦\n- б\n\n  в\n\n---\n\n\nг");
        press(Rule, "> а¦\n> б", "> а¦\n> б\n\n---\n");
        press(Rule, "а\n¦\nб", "а\n¦\n---\n\nб");
        // `---` in the first line could begin a YAML block.
        press(Rule, "¦", "¦\n---\n");
        press(Rule, "[а]: u¦\nб", "[а]: u¦\n\n---\n\nб");
    }

    #[test]
    fn rule_with_selection() {
        press(Rule, "‹а› б\n\nв", "‹а› б\n\n---\n\nв");
    }

    #[test]
    fn rule_again() {
        press(Rule, "а¦\n\n---\n\nб", "а¦\n\n---\n\n---\n\nб");
        press(Rule, "---¦\nб", "---¦\n\n---\n\nб");
        assert!(!is_pressed(Rule, "---¦"));
    }

    #[test]
    fn rule_after_several_lines() {
        press(Rule, "‹а\n\nб›\nв\n\nг", "‹а\n\nб›\nв\n\n---\n\nг");
        press(Rule, "‹а›\n\n‹б›\n\nв", "‹а›\n\n‹б›\n\n---\n\nв");
    }

    // ---- States and other rules ----------------------------------------------------------------------------

    const ALL: [Button; 12] =
        [BOLD, ITALIC, STRIKE, HIGHLIGHTER, CODE, Heading(0), Heading(2), Quote, CodeBlock, Rule, Link, Image];

    /// FR-W12.
    #[test]
    fn pressed_buttons() {
        let pressed = |marked: &str| ALL.into_iter().filter(|b| is_pressed(*b, marked)).collect::<Vec<_>>();
        assert_eq!(pressed("а¦"), [Heading(0)]);
        assert_eq!(pressed("> ## **_а¦_** б"), [BOLD, ITALIC, Heading(2), Quote]);
        assert_eq!(pressed("~~[`а¦`](u)~~"), [STRIKE, CODE, Heading(0), Link]);
        assert_eq!(pressed("```\nа¦\n```"), [CodeBlock]);
        assert_eq!(pressed("![а¦](u)"), [Heading(0), Image]);
        assert_eq!(pressed("**а** ¦ **б**"), [Heading(0)]);
        assert_eq!(pressed("‹**а** **б**\n\n- **в**›"), [BOLD, Heading(0)]);
        assert_eq!(pressed("‹## а\n## б›"), [Heading(2)]);
        // FR-W15: a part of the selection is not enough.
        assert_eq!(pressed("‹**а** б›"), [Heading(0)]);
        assert_eq!(pressed("‹## а\nб›"), []);
        assert_eq!(pressed("‹> а\n\nб›"), [Heading(0)]);
        assert_eq!(pressed("‹```\nа\n```\nб›"), [Heading(0)]);
    }

    /// FR-W16.
    #[test]
    fn available_buttons() {
        let off = |marked: &str| ALL.into_iter().filter(|b| !is_enabled(*b, marked)).collect::<Vec<_>>();
        let blocks = [Heading(0), Heading(2), Quote, CodeBlock, Rule];
        assert_eq!(off("а¦"), []);
        assert_eq!(off("¦"), []);
        assert_eq!(off("- ¦"), []);
        for code in
            ["```\nа¦\n```", "``¦`\nа\n```", "```\n¦\n```", "    а¦", "> ~~~\n> ‹а\n> б›\n> ~~~", "```\n**¦**\n```"]
        {
            assert_eq!(off(code), ALL.into_iter().filter(|b| *b != CodeBlock).collect::<Vec<_>>(), "{code:?}");
        }
        assert_eq!(off("---\nа¦: b\n---"), ALL);
        assert_eq!(off("|а¦|\n|-|"), blocks);
        assert_eq!(off("‹а› ‹б›"), [Link, Image]);
        assert_eq!(off("¦а\n¦б"), [Link, Image]);
        assert_eq!(off("‹а\nб›"), [Link, Image]);
    }

    /// FR-W15.
    #[test]
    fn longer_marks_of_code() {
        toggle(CODE, "‹а`б›", "``‹а`б›``");
        press(CODE, "‹а``б`›", "``` ‹а``б`› ```");
        press(CODE, "``` ‹а``б`› ```", "‹а``б`›");
        press(CODE, "‹`а` б›", "`‹а б›`");
    }

    /// FR-W15: one node instead of several.
    #[test]
    fn partly_formatted() {
        press(BOLD, "‹а **б** в›", "**‹а б в›**");
        press(BOLD, "‹а **б› в**", "**‹а б› в**");
        press(BOLD, "**а**б¦", "**аб¦**");
        press(ITALIC, "‹а _б_›", "*‹а б›*");
    }

    /// In code a backslash is a plain character: it leaves the code alone and does not break the mark after it.
    #[test]
    fn backslash_in_code() {
        // Found by `random_texts`: the button was available and did nothing.
        press(CODE, "\\``‹\\›*`", "\\`\\‹\\›`*`");
        press(CODE, "`‹а\\›*`", "‹а\\\\›`*`");
        press(CODE, "`‹а\\›б`", "‹а\\\\›`б`");
        press(CODE, "`‹а\\\\›б`", "‹а\\\\›`б`");
        press(CODE, "`а\\‹б›`", "`а\\`‹б›");
        for text in ["\\``‹\\›*`", "`‹а\\›*`", "`‹а\\›б`"] {
            assert!(!is_pressed(CODE, &changed(text, |p| p.press(CODE)).unwrap()), "{text}");
        }
    }

    /// Found by `random_texts`: the marks around the rest would be the old ones, and nothing would change.
    #[test]
    fn style_inside_the_same_style() {
        press(ITALIC, "**а# ``*‹---›*~~~~    >*", "*а# ``‹---›~~~~    >");
        press(ITALIC, "**а*‹б›*в*", "*а‹б›в");
        press(ITALIC, "*а (*‹б›*) в*", "а (‹б›) в");
        press(BOLD, "**а (**‹б›**) в**", "а (‹б›) в");
        // Where the rest can keep the style, it does.
        press(ITALIC, "*а *‹б›* в*", "*а* ‹б› *в*");
    }

    /// Found by `random_texts`: the YAML block stays out of the quote, and the button is about the other lines.
    #[test]
    fn quote_after_front_matter() {
        toggle(Quote, "-‹--\n---\nа›", "-‹--\n---\n> а›");
        press(Quote, "---\n\n---¦\n> б ‹в›", "---\n\n---¦\nб ‹в›");
        assert!(!is_pressed(Quote, "-‹--\n---›\n> а") && !is_enabled(Quote, "-‹--\n---›\n> а"));
    }

    /// Outside code a mark after a backslash would not be a mark. Before a letter the backslash is a plain character.
    #[test]
    fn style_after_backslash() {
        for (button, m) in STYLES {
            press(button, "\\‹*›", &format!("{m}\\‹*›{m}"));
            press(button, "\\‹б›", &format!("\\\\{m}‹б›{m}"));
            press(button, "C:\\dir\\‹file›", &format!("C:\\dir\\\\{m}‹file›{m}"));
            press(button, "C:\\dir\\fi¦le", &format!("C:\\dir\\\\{m}fi¦le{m}"));
            press(button, &format!("C:\\dir\\\\{m}‹file›{m}"), "C:\\dir\\\\‹file›");
            for before in ["\\‹*›", "\\‹б›", "C:\\dir\\‹file›"] {
                let after = changed(before, |p| p.press(button)).unwrap();
                assert!(is_pressed(button, &after), "{after}");
            }
        }
    }

    /// The same for a cursor without a word.
    #[test]
    fn cursor_after_backslash() {
        for (button, m) in STYLES {
            press(button, "C:\\dir\\¦", &format!("C:\\dir\\\\{m}¦{m}"));
            press(button, &format!("C:\\dir\\\\{m}¦{m}"), "C:\\dir\\\\¦");
            press(button, "\\¦ б", &format!("\\\\{m}¦{m} б"));
            press(button, "\\\\¦", &format!("\\\\{m}¦{m}"));
            // The escaped character stays escaped.
            toggle(button, "¦\\*", &format!("{m}¦{m}\\*"));
            press(button, "\\¦*", &format!("{m}¦{m}\\*"));
        }
    }

    /// Found by `random_texts`: nothing can be done with the backslash, and the button did nothing.
    #[test]
    fn backslash_before_a_space() {
        press(STRIKE, "‹\\ ~~а б ›в~~", "‹\\ а б ›~~в~~");
        press(STRIKE, "‹\\ ~~а›~~", "‹\\ а›");
        press(BOLD, "‹\\\\ **а**›", "**‹\\\\ а›**");
    }

    /// Every node on its own: the style goes away from all of it if the selected part would keep it.
    #[test]
    fn style_of_a_part_that_would_stay() {
        for (button, m) in [(ITALIC, "*"), (ITALIC, "_"), (BOLD, "**"), (BOLD, "__")] {
            let with = |text: &str| text.replace('*', m);
            press(button, &with("*а (*‹б›*) в*"), "а (‹б›) в");
            press(button, &with("*а (‹б›) в*"), "а (‹б›) в");
            press(button, &with("*а (*‹б›*) в* г *‹д›*"), "а (‹б›) в г ‹д›");
            press(button, &with("*‹д›* г *а (*‹б›*) в*"), "‹д› г а (‹б›) в");
            press(button, &with("*а (*‹б›*) в*\n\n*‹д›*"), "а (‹б›) в\n\n‹д›");
        }
        // The other node keeps the style of its rest.
        press(ITALIC, "*а (*‹б›*) в* *г ‹д›*", "а (‹б›) в *г* ‹д›");
    }

    /// The text of a heading does not become a list or another block.
    #[test]
    fn heading_like_a_block() {
        for (on, off) in [
            ("## 1. Введение¦", "1\\. Введение¦"),
            ("## 12) а¦", "12\\) а¦"),
            ("## - а¦", "\\- а¦"),
            ("## + а¦", "\\+ а¦"),
            ("## * а¦", "\\* а¦"),
            ("## > а¦", "\\> а¦"),
            ("## # а¦", "\\# а¦"),
            ("## ***¦", "\\***¦"),
            ("## ~~~¦", "\\~~~¦"),
            ("## [а]: б¦", "\\[а]: б¦"),
            ("> - ## 1. а¦", "> - 1\\. а¦"),
            ("- ## [ ] а¦", "- \\[ ] а¦"),
            ("а\n## ==¦", "а\n\\==¦"),
        ] {
            press(Heading(2), on, off);
            press(Heading(0), on, off);
            assert!(is_pressed(Heading(0), off), "{off}");
            // Nothing is lost by the next presses.
            let again = changed(off, |p| p.press(Heading(2))).unwrap();
            if !off.starts_with(['>', '-']) {
                press(Heading(2), &again, off);
            }
        }
        press(Heading(1), "‹# 1. а\n# 2. б›", "‹1\\. а\n2\\. б›");
        for text in ["1.а", "2025", "-а", "**а** б", "`а`", "[а](u)", "<b>а</b>", "1\\. а", "==", "[ ] а"] {
            press(Heading(2), &format!("## {text}¦"), &format!("{text}¦"));
        }
    }

    /// What is below does not make the text a heading again.
    #[test]
    fn heading_above_a_rule() {
        for (on, off) in [
            ("## а¦\n---\nб", "а¦\n\n---\nб"),
            ("## а ##¦\n---", "а¦\n\n---"),
            ("## а¦\n===", "а¦\n\n==="),
            ("## а¦\n-", "а¦\n\n-"),
            ("а¦\n---\n---", "а¦\n\n---"),
            ("## а¦\nб\n---", "а¦\n\nб\n---"),
            ("> ## а¦\n> ---", "> а¦\n>\n> ---"),
            ("- ## а¦\n  ---", "- а¦\n\n  ---"),
            ("‹## а\n## б›\n---", "‹а\nб›\n\n---"),
        ] {
            press(Heading(2), on, off);
            press(Heading(0), on, off);
            assert!(is_pressed(Heading(0), off), "{off}");
            // The next presses do not take the rule away. A heading takes the place of a list item.
            if !off.starts_with('-') {
                let again = changed(off, |p| p.press(Heading(2))).unwrap();
                press(Heading(2), &again, off);
            }
        }
        // The line below is selected too.
        for (on, off) in [
            ("‹## а\n===›\nб", "‹а\n\n===›\nб"),
            ("‹## а\n===›", "‹а\n\n===›"),
            ("‹## а\n## б\n===›", "‹а\nб\n\n===›"),
            ("‹## а\n===\n## б\n===›", "‹а\n\n===\nб\n\n===›"),
            ("‹а\n---\n===›", "‹а\n\n===›"),
            ("> ‹## а\n> ===›\n> б", "> ‹а\n>\n> ===›\n> б"),
            ("‹## а\n## ===›\n---", "‹а\n\\===›\n\n---"),
        ] {
            press(Heading(0), on, off);
            assert!(is_pressed(Heading(0), off), "{off}");
            // Elsewhere the line gets a backslash, which is not seen.
            if !off.starts_with('>') && !off.contains('\\') {
                let again = changed(off, |p| p.press(Heading(2))).unwrap();
                press(Heading(2), &again, off);
            }
        }
        // These are not a line under a heading.
        for below in ["***", "\n---", "    ---", "б"] {
            press(Heading(2), &format!("## а¦\n{below}"), &format!("а¦\n{below}"));
        }
        press(Heading(2), "> ## а¦\n---", "> а¦\n---");
    }

    /// An empty line under a former heading leaves the next line under a heading without its text: the line after it
    /// must not take that one as its new text.
    #[test]
    fn heading_above_several_underlines() {
        for (on, off) in [
            ("‹## а\n===›\n===\n===", "‹а\n\n===›\n\n==="),
            ("‹## а\n===›\n===\n---", "‹а\n\n===›\n\n---"),
            ("‹## а\n===›\n---\n===", "‹а\n\n===›\n\n==="),
            ("‹## а\n===›\n---\n---", "‹а\n\n===›\n\n---"),
            ("‹## а\n===\n===\n===›", "‹а\n\n===\n\n===›"),
            // Each of these is made plain text, and each would be a line under the one before it.
            ("‹## а\n===\n===\n===\n===\n===\n===›", "‹а\n\n===\n\n===\n\n===›"),
            // Without the lines in the selection all three stay as they are.
            ("## а¦\n===\n===\n===", "а¦\n\n===\n===\n==="),
            ("## а¦\n---\n---\n---", "а¦\n\n---\n---\n---"),
            ("## а¦\n===\n---\n===", "а¦\n\n===\n---\n==="),
        ] {
            press(Heading(0), on, off);
            assert!(is_pressed(Heading(0), off), "{off}");
            assert_eq!(changed(off, |p| p.press(Heading(0))), None, "{off}");
        }
    }

    /// A former heading must not take in the heading below it: in a quote or a list item it goes on with a line
    /// without markers, and that line cannot have `===` then.
    #[test]
    fn heading_above_a_heading() {
        for (on, off) in [
            ("> ## г¦\nа\n===", "> г¦\n\nа\n==="),
            ("> ## г¦\nа\n---", "> г¦\n\nа\n---"),
            ("- ## г¦\nа\n===", "- г¦\n\nа\n==="),
            ("> > ## г¦\nа\nб\n===", "> > г¦\n\nа\nб\n==="),
            ("## г¦\nа\n===", "г¦\n\nа\n==="),
        ] {
            press(Heading(0), on, off);
            assert!(is_pressed(Heading(0), off), "{off}");
            assert_eq!(changed(off, |p| p.press(Heading(0))), None, "{off}");
        }
    }

    /// The YAML block selected with the rest of the text, as with ⌘A, does not count.
    #[test]
    fn code_block_after_front_matter() {
        toggle(CodeBlock, "‹---\nа: б\n---\nв\n\nг›", "‹---\nа: б\n---\n```\nв\n\nг›\n```");
        press(CodeBlock, "‹---\nа: б\n---\n```\nв\n```›", "‹---\nа: б\n---\nв›");
        assert_eq!(changed("‹---\nа: б\n---\n```\nв\n```›", |p| p.press(Quote)), None);
        assert!(!is_enabled(Quote, "‹---\nа: б\n---\n```\nв\n```›"));
        // Nothing but the YAML block, maybe with empty lines after it.
        for front in
            ["‹---\nа: б\n---›", "---\n‹а›: б\n---\nв", "---\n¦\n---", "‹---\nа: б\n---\n\n›", "‹---\n---\n\n\n›а"]
        {
            for button in [Quote, CodeBlock] {
                assert!(!is_pressed(button, front) && !is_enabled(button, front), "{button:?} {front:?}");
                assert_eq!(changed(front, |p| p.press(button)), None);
            }
        }
        // An empty line after it on its own.
        press(Quote, "---\nа: б\n---\n¦", "---\nа: б\n---\n> ¦");
    }

    /// Brackets in code are plain characters, and so is a backslash before them.
    #[test]
    fn brackets_in_code_of_a_link() {
        for text in ["`[`", "а `]` [б]", "`` ]`[ ``", "`а\\`"] {
            assert_eq!(label(text), text);
            for button in [Link, Image] {
                let after = changed("¦", |p| p.insert(button, text, "u")).unwrap().replace("](u)¦", "¦](u)");
                assert_eq!(form(button, &after).map(|f| (f.0, f.1)), Some((text.into(), "u".into())), "{after}");
            }
        }
        check(link("`[`", "u"), "‹`[`›", "[‹`[`›](u)");
        // Outside code they are as before.
        assert_eq!(label("`[` ["), "`[` \\[");
        assert_eq!(label("\\`[`"), "\\`\\[`");
        assert_eq!(label("``[`"), "``\\[`");
    }

    /// A line that goes on with a quote without `>`.
    #[test]
    fn quote_without_its_mark() {
        press(Quote, "> а\nб¦", "а\nб¦");
        press(Quote, "> а\n‹б\nв›\n\nг", "а\n‹б\nв›\n\nг");
        press(Quote, "- > а\n  б¦", "- а\n  б¦");
        press(Quote, "> - а\nб¦", "- а\nб¦");
        for (text, pressed) in [("> а\nб¦", true), ("‹> а\nб›", true), ("> а\n\nб¦", false), ("> # а\nб¦", false)]
        {
            assert_eq!(is_pressed(Quote, text), pressed, "{text}");
        }
    }

    /// FR-W12 for lists: as the host reads the lines, so that a pressed button removes the markers.
    #[test]
    fn pressed_lists() {
        const LISTS: [List; 3] = [List::Bulleted, List::Numbered, List::Check];
        let pressed = |marked: &str| LISTS.into_iter().filter(|l| is_pressed(Button::List(*l), marked)).collect();
        for (text, want) in [
            ("- а¦", vec![List::Bulleted]),
            ("* а\n  + ‹б›", vec![List::Bulleted]),
            ("- ¦", vec![List::Bulleted]),
            ("‹- а\n\n- б\n›в", vec![List::Bulleted]),
            ("- [y] а¦", vec![List::Bulleted]),
            ("1. а¦", vec![List::Numbered]),
            ("‹1) а\n   2. [ ] б›", vec![List::Numbered]),
            ("- [ ] а¦", vec![List::Check]),
            ("‹- [ ] а\n  * [x] б\n+ [X]›", vec![List::Check]),
            // Not all of the lines, or lists of several kinds.
            ("‹- а\nб›", vec![]),
            ("‹- а\n1. б›", vec![]),
            ("‹- а\n- [ ] б›", vec![]),
            ("¦- а\n\nб¦", vec![]),
            // Not lists.
            ("а¦", vec![]),
            ("¦", vec![]),
            ("- а\n\n¦\n- б", vec![]),
            ("-а¦", vec![]),
            ("1234567890. а¦", vec![]),
            ("- - -¦", vec![]),
            ("> - а¦", vec![]),
            ("```\n- а¦\n```", vec![]),
            ("---\n- а¦\n---", vec![]),
        ] {
            let got: Vec<List> = pressed(text);
            assert_eq!(got, want, "{text:?}");
        }
        for list in LISTS.map(Button::List) {
            assert!(is_enabled(list, "а¦") && is_enabled(list, "- а¦"));
            assert!(!is_enabled(list, "```\n- а¦\n```") && !is_enabled(list, "|а¦|\n|-|"));
            assert_eq!(changed("- а¦", |p| p.press(list)), None);
        }
    }

    /// The nodes of a line are found by a binary search: a long paragraph is not looked through for every line.
    #[test]
    fn long_paragraph() {
        const LINES: usize = 5_000;
        let line = "а **б** *в* `г` ~~д~~ ==ж== [е](u)";
        // On their own, and all of them inside one more node.
        for (open, close) in [("", ""), ("__", " ж__")] {
            let text = format!("{open}{}{close}", [line; LINES].join("\n"));
            let all = Range16::new(0, znotes_plugin::utf16_len(&text));
            let page = Page::new(&text, &[all]);
            assert_eq!(page.blocks.len(), 1);
            for (button, _) in STYLES {
                page.looked.set(0);
                assert_eq!((page.pressed(button), page.enabled(button)), (button == BOLD && !open.is_empty(), true));
                let steps = page.looked.get();
                assert!((LINES..LINES * 400).contains(&steps), "{button:?}: {steps}");
                page.looked.set(0);
                assert!(page.press(button).unwrap().is_some());
                let steps = page.looked.get();
                assert!((LINES..LINES * 800).contains(&steps), "{button:?}, the action: {steps}");
            }
        }
    }

    /// Texts of one shape and `SIZE` bytes, and a cursor in the middle of each.
    fn hard_texts() -> Vec<(&'static str, String, usize)> {
        const SIZE: usize = 100_000;
        let nested = |open: &str, close: &str| {
            let n = SIZE / (open.len() + close.len());
            (open.repeat(n) + "a" + &close.repeat(n), n * open.len())
        };
        let line = |piece: &str| (piece.repeat(SIZE / piece.len()), SIZE / piece.len() / 2 * piece.len() + 1);
        let (half, quarter) = (SIZE / 2, SIZE / 4);
        let mut out = Vec::new();
        let mut add = |name, (text, at)| out.push((name, text, at));
        add("nested images", nested("![", "](u)"));
        add("nested links", nested("[", "](u)"));
        add("nested *", nested("*", "*"));
        add("nested _", nested("_a ", " a_"));
        let lines = "![".repeat(quarter / 3) + &"b\n".repeat(half / 2) + &"](u)".repeat(quarter / 3);
        add("many lines inside", (lines, half));
        add("many nodes in a line", line("*a* "));
        add("a long word", ("a".repeat(half) + " " + &"*a* ".repeat(half / 4), quarter));
        add("marks without a text", ("~".repeat(SIZE), half));
        add("backslashes before marks", ("\\".repeat(SIZE - 4_000) + &"~".repeat(4_000), SIZE - 2_000));
        add("lines without their >", (">".repeat(half) + "a\n" + &"b\n".repeat(quarter), half));
        add("a long first line", (format!("> {}\n{}", "1".repeat(half), "b\n".repeat(quarter)), quarter));
        add("spaces in a list", (format!("- a\n\n{}b", " ".repeat(SIZE)), half));
        add("spaces in a paragraph", (format!("- a\n  b\n{}b\n", " ".repeat(SIZE)), half));
        add("a block of code in quotes", (format!("{0}```\n{0}b\n", ">".repeat(half)), half + 1));
        add("code and brackets", line("`a`[]"));
        add("halves of code", line("\\``a"));
        add("many comparisons", line("a==b "));
        add("a list", line("- a\n"));
        add("a list in a footnote", ("[^1]: a\n\n".to_string() + &"    - a\n".repeat(SIZE / 8), half));
        add("runs of `", ((1..440).map(|n| "`".repeat(n) + " a ").collect(), half));
        out
    }

    /// What all the buttons do with a text, one after another. The time is with a reserve: it is a debug build, and
    /// Intel runners of CI need up to three times more than Apple Silicon.
    #[test]
    fn the_limit_of_work() {
        const LONGEST: Duration = Duration::from_secs(4);
        // `Ok(true)`: something was refused. `Err`: something took too long.
        fn refuses(name: &str, text: &str, middle: usize) -> Result<bool, String> {
            let end = text.len() as u32;
            let mut refused = false;
            for (start, len) in [(0, 0), (middle as u32, 0), (end, 0), (0, end)] {
                let page = Page::new(text, &[Range16::new(start, len)]);
                let steps = page.left.get();
                let mut act = |what: &str, f: &dyn Fn()| {
                    page.left.set(steps);
                    let took = took(f);
                    refused |= page.is_over();
                    if took < LONGEST {
                        Ok(())
                    } else {
                        Err(format!("{name}, {start} {len}, {what}: {took:?}"))
                    }
                };
                act("the state", &|| {
                    let _ = ALL.map(|b| page.state(b));
                })?;
                for b in ALL {
                    act(&format!("{b:?}"), &|| match page.form(b) {
                        Ok(Some(f)) => drop(page.insert(b, &f.text, "z")),
                        Ok(None) => drop(page.press(b)),
                        Err(TooHard) => {}
                    })?;
                }
            }
            Ok(refused)
        }
        let texts = hard_texts();
        let count = texts.len();
        let texts = Arc::new(Mutex::new(texts.into_iter()));
        let (tx, rx) = channel();
        // Not a thread for every text: the other tests need the processors too. And not scoped threads: without the
        // limit a text may take many minutes, and the test fails at the first answer that is too late.
        for _ in 0..std::thread::available_parallelism().map_or(1, |n| n.get()) {
            let (texts, tx) = (texts.clone(), tx.clone());
            std::thread::spawn(move || loop {
                let Some((name, text, middle)) = texts.lock().unwrap().next() else { break };
                if tx.send((name, refuses(name, &text, middle))).is_err() {
                    break;
                }
            });
        }
        drop(tx);
        let answers: Vec<_> = rx.iter().map(|(name, refused)| (name, refused.unwrap())).collect();
        assert_eq!(answers.len(), count, "a thread panicked");
        let refused: Vec<&str> = answers.into_iter().filter_map(|(name, refused)| refused.then_some(name)).collect();
        let want = ["nested images", "nested *", "many lines inside", "many nodes in a line", "a long word"];
        assert!(want.iter().all(|n| refused.contains(n)), "{refused:?}");
        let simple = [
            "nested links",
            "spaces in a list",
            "spaces in a paragraph",
            "code and brackets",
            "halves of code",
            "runs of `",
            "a list",
            "a list in a footnote",
        ];
        assert!(!simple.iter().any(|n| refused.contains(n)), "{refused:?}");
    }

    /// The editor does not put a cursor there, but another program may.
    #[test]
    fn inside_a_line_break() {
        for text in ["\r\n", "а\r\n", "а\r\nб", "- а\r\n\r\n", "|а|\r\n|-|\r\n"] {
            let inside = text.encode_utf16().position(|u| u == 13).unwrap() as u32 + 1;
            let end = text.encode_utf16().count() as u32;
            for (start, len) in [(inside, 0), (0, inside), (inside, end - inside)] {
                let page = Page::new(text, &[Range16::new(start, len)]);
                let moved = |at| if at == inside { at - 1 } else { at };
                let (from, to) = (moved(start), moved(start + len));
                let same = Page::new(text, &[Range16::new(from, to - from)]);
                for b in ALL {
                    assert_eq!(page.state(b), same.state(b), "{text:?} {start} {len} {b:?}");
                    assert_eq!(page.press(b), same.press(b), "{text:?} {start} {len} {b:?}");
                    assert_eq!(page.insert(b, "x", "y"), same.insert(b, "x", "y"), "{text:?} {start} {len} {b:?}");
                }
            }
        }
    }

    /// After the limit nothing of what was found goes out.
    #[test]
    fn nothing_after_the_limit() {
        let text = "a **b** [c](u) d";
        for at in [0, 5, 9] {
            let page = Page::new(text, &[Range16::new(at, 0)]);
            for b in ALL {
                page.left.set(0);
                assert_eq!((page.press(b), page.form(b)), (Err(TooHard), Err(TooHard)), "{b:?}");
                assert_eq!((page.insert(b, "x", "y"), page.unlink()), (Err(TooHard), Err(TooHard)), "{b:?}");
            }
        }
        // At any step before the end.
        let text = "*a **b** c* d ~~e~~ [f](u)";
        for b in ALL {
            let all = [Range16::new(0, text.len() as u32)];
            let act = |page: &Page| match b {
                Link | Image => page.insert(b, "x", "y"),
                _ => page.press(b),
            };
            let page = Page::new(text, &all);
            let (before, want) = (page.left.get(), act(&page));
            let steps = before - page.left.get();
            assert!(want.is_ok());
            for left in 0..=steps {
                page.left.set(left);
                assert_eq!(act(&page), Err(TooHard), "{b:?}: {left} of {steps}");
            }
            page.left.set(steps + 1);
            assert_eq!(act(&page), want, "{b:?}");
        }
    }

    /// An ordinary document of the largest size, all of it selected, is far from the limit.
    #[test]
    fn ordinary_documents_have_no_limit() {
        let part = "## A **heading**\n\nSome *words* of a [paragraph](http://a.example) with `code`, ~~marks~~ and\n\
                    **another *line* of it**, up to the end.\n\n- an item\n- **one more** item\n  - inside\n\n> A quote\n\n\
                    ```\ncode\n```\n\n|a|b|\n|-|-|\n|*c*|d|\n\n";
        let text = part.repeat(crate::modes::BIG as usize / part.len());
        let page = Page::new(&text, &[Range16::new(0, text.len() as u32)]);
        let before = page.left.get();
        for b in ALL {
            page.left.set(before);
            page.state(b);
            assert!(before - page.left.get() < before / 10, "{b:?}: {} of {before}", before - page.left.get());
        }
        page.left.set(before);
        assert!(page.press(BOLD).unwrap().is_some());
        assert!(before - page.left.get() < before / 5, "{} of {before}", before - page.left.get());
    }

    /// Other nodes stay whole.
    #[test]
    fn marks_inside_marks() {
        toggle(BOLD, "*‹а›*", "***‹а›***");
        toggle(ITALIC, "**а ‹б›**", "**а *‹б›***");
        toggle(ITALIC, "**‹а› б**", "***‹а›* б**");
        press(BOLD, "‹а *б› в*", "**‹а** ***б›** в*");
        press(BOLD, "[а ‹б](u) в›", "[а **‹б**](u) **в›**");
        press(BOLD, "[а](u¦v)", "**[а](u¦v)**");
        press(BOLD, "а `б¦ в`", "а **`б¦ в`**");
        press(BOLD, "![а¦](u)", "**![а¦](u)**");
        press(BOLD, "_а¦_", "_**а¦**_");
        // A backslash belongs to the character after it.
        press(BOLD, "а\\‹*б›", "а**\\‹*б›**");
        press(BOLD, "‹а\\›*б", "**‹а**\\›*б");
    }

    /// FR-W16: every cursor and piece on its own.
    #[test]
    fn several_selections() {
        press(BOLD, "а¦ б¦\n¦в", "**а¦** **б¦**\n**¦в**");
        press(BOLD, "‹аб›в\n‹гд›е\n¦", "**‹аб›**в\n**‹гд›**е\n¦");
        press(BOLD, "**‹аб›**в\n**‹гд›**е", "‹аб›в\n‹гд›е");
        press(ITALIC, "а¦б¦в", "*а¦б¦в*");
        press(Quote, "¦а\n\n¦б\nв¦", "> ¦а\n\n> ¦б\n> в¦");
    }

    /// AC-W8, the path; FR-W17.
    #[test]
    fn addresses_of_files() {
        let at = |file: &str, folder: &str| address(Path::new(file), Some(Path::new(folder)));
        assert_eq!(at("/docs/img/мой кот.png", "/docs"), "img/мой%20кот.png");
        assert_eq!(at("/docs/a.png", "/docs/"), "a.png");
        assert_eq!(at("/a/b/c.png", "/a/d/e"), "../../b/c.png");
        assert_eq!(at("/x/c.png", "/a"), "../x/c.png");
        assert_eq!(at("/a/10:30.png", "/a"), "./10:30.png");
        assert_eq!(address(Path::new("/мои фото/a.png"), None), "/мои%20фото/a.png");
    }

    /// FR-W17: the parser reads the same address, and the same file is found by it.
    #[test]
    fn addresses_are_read_back() {
        let root = crate::files::tests::Folder::new("edits");
        for name in [
            "мой кот.png",
            "а (1).png",
            "а)(.png",
            "100%25.png",
            "a#b?.png",
            "a&amp;b.png",
            "a\\b`c.png",
            "[<\">].png",
            "a|b*.png",
        ] {
            let file = root.file(name);
            let url = address(&file, Some(&root.0));
            for before in ["¦", "|¦ |\n|-|"] {
                let after = changed(before, |p| p.insert(Image, "x", &url)).unwrap().replace(")¦", "¦)");
                assert_eq!(form(Image, &after), Some(("x".into(), url.clone(), true, false)), "{after}");
            }
            assert_eq!(crate::files::find(&url, Some(&root.0)), crate::files::Found::File(file));
        }
        for url in
            ["http://a.b/c_(d)", "http://a.b/(c", "http://a.b/c)", "a?b=1&copy;=2", "a\\*b", "a|b", "a*b*", "ф_ы_"]
        {
            for before in ["¦", "|¦ |\n|-|"] {
                let after = changed(before, |p| p.insert(Link, "x", url)).unwrap().replace(")¦", "¦)");
                assert_eq!(form(Link, &after), old("x", url), "{after}");
            }
        }
        check(link("x", "http://a.b/мой кот"), "¦", "[x](http://a.b/мой%20кот)¦");
    }

    /// Random numbers. `SEED` repeats a failed run.
    fn random() -> impl FnMut(usize) -> usize {
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos() as u64;
        let mut state = std::env::var("SEED").map_or(now, |s| s.parse().unwrap());
        println!("SEED={state}");
        move |n| {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (state >> 33) as usize % n
        }
    }

    /// One or two selections or cursors.
    fn random_selection(text: &str, random: &mut impl FnMut(usize) -> usize) -> Vec<Range16> {
        let inside = |i: &usize| !(text[..*i].ends_with('\r') && text[*i..].starts_with('\n'));
        let ends: Vec<usize> = text.char_indices().map(|c| c.0).chain([text.len()]).filter(inside).collect();
        let mut at: Vec<usize> = (0..[2, 2, 2, 4][random(4)]).map(|_| ends[random(ends.len())]).collect();
        at.sort_unstable();
        if random(3) == 0 {
            at[1] = at[0];
        }
        let units = |i: usize| znotes_plugin::utf16_len(&text[..i]);
        let mut out: Vec<_> = at.chunks(2).map(|c| Range16::new(units(c[0]), units(c[1]) - units(c[0]))).collect();
        out.dedup();
        out
    }

    fn letters(text: &str) -> String {
        text.chars().filter(|c| c.is_alphabetic()).collect()
    }

    fn selected_letters(text: &str, selection: &[Range16]) -> Vec<String> {
        let units: Vec<u16> = text.encode_utf16().collect();
        selection
            .iter()
            .map(|s| letters(&String::from_utf16_lossy(&units[s.start as usize..s.end() as usize])))
            .collect()
    }

    /// Any text and any selection, mostly broken Markdown: all the letters stay, and so do the selected ones.
    #[test]
    fn random_texts() {
        const PIECES: [&str; 57] = [
            ":cat:",
            ":",
            "> [!NOTE]\n",
            "> [!tip] ",
            "а",
            "б в",
            "c",
            "😀",
            " ",
            " ",
            "\n",
            "\n",
            "\n\n",
            "\r",
            "\r\n",
            "**",
            "**",
            "*",
            "*",
            "_",
            "__",
            "~~",
            "~",
            "`",
            "``",
            "```\n",
            "~~~",
            "- ",
            "1. ",
            "- [ ] ",
            "> ",
            ">",
            "# ",
            "## ",
            "===",
            "---",
            "[",
            "](u)",
            "![",
            "|",
            "|-|",
            "    ",
            "\\",
            "<b>",
            "==",
            "==",
            ": ",
            "\n: ",
            "~ ",
            "^",
            "^",
            "~",
            "2",
            "[^1]",
            "[^я]",
            "\n\n[^1]: ",
            " {#a}",
        ];
        let mut random = random();
        for _ in 0..2_000 {
            let text: String = (0..random(14) + 1).map(|_| PIECES[random(PIECES.len())]).collect();
            let selection = random_selection(&text, &mut random);
            let page = Page::new(&text, &selection);
            for button in ALL {
                let marked = write(&text, &selection);
                let form = page.form(button).unwrap();
                let change = match &form {
                    Some(f) => page.insert(button, &f.text, "z"),
                    None => page.press(button),
                };
                // Around some of `==` there would be another highlight, and in broken Markdown none.
                if (button == HIGHLIGHTER || page.kept() > 0) && change.is_err() {
                    continue;
                }
                let change = change.unwrap();
                assert!(button == Heading(0) || change.is_some() == page.enabled(button), "{button:?} {marked:?}");
                let Some(change) = change else { continue };
                let new = apply(&text, &change);
                // An address is replaced, and the language of a code block goes away with its marks.
                if form.is_none() && !(button == CodeBlock && page.pressed(button)) {
                    let after = write(&new, &change.selection);
                    assert_eq!(letters(&new), letters(&text), "{button:?} {marked:?} {after:?}");
                    let (new, old) = (selected_letters(&new, &change.selection), selected_letters(&text, &selection));
                    assert_eq!(new, old, "{button:?} {marked:?} {after:?}");
                }
            }
        }
    }

    /// Correct Markdown: a press turns a style on or off for the parser too, and the other styles stay as they were.
    #[test]
    fn random_styles() {
        const PIECES: [&str; 31] = [
            ":cat:",
            "**:cat:** :+1:!",
            "a==b",
            "x==1",
            "f(x)==1",
            "a == b",
            "аб",
            "в г",
            "😀",
            "**д е**",
            "*ж з*",
            "~~и к~~",
            "`л м`",
            "**н *о п* р**",
            "*с **т у***",
            "[ф х](u)",
            "[**ц** ч](u)",
            "~~ш *щ*~~",
            "__э__",
            "==ъ ы==",
            "==ь **ю**==",
            "~~я ==а==~~",
            "_ю_",
            "x^2^",
            "x^10^y^2^z",
            "H~2~O",
            "C~6~H~12~O~6~",
            "**y^я^ б**",
            "й[^1]",
            "\n",
            "\n\n",
        ];
        const COMPARED: [&str; 3] = ["a==b", "==1", "a == b"];
        const STARTS: [&str; 7] = ["", "", "- ", "> ", "## ", ": ", "[^1]: "];
        let mut random = random();
        for _ in 0..2_000 {
            let mut text = STARTS[random(STARTS.len())].to_string();
            for _ in 0..random(8) + 1 {
                let piece = PIECES[random(PIECES.len())];
                text += piece;
                text += if piece.starts_with('\n') { STARTS[random(STARTS.len())] } else { " " };
            }
            if text.contains("й[^1]") {
                text += "\n\n[^1]: ё";
            }
            let selection = random_selection(&text, &mut random);
            // Something to press on, and not two cursors around one place.
            let filled = selected_letters(&text, &selection).iter().all(|s| !s.is_empty());
            if !filled && !(selection.len() == 1 && selection[0].is_empty()) {
                continue;
            }
            let page = Page::new(&text, &selection);
            // The text without the marks of highlights.
            let plain = |text: &str| {
                let mut out = text.to_string();
                let marks = Page::new(text, &[]).highlights();
                marks.iter().rev().for_each(|m| out.replace_range(*m..m + HIGHLIGHT.len(), ""));
                out.replace("====", "")
            };
            // Two of them may be a highlight already: `f(x)==1 and y==2`.
            let count = |text: &str| COMPARED.map(|c| text.matches(c).count());
            if count(&plain(&text)) != count(&text) {
                continue;
            }
            let compared = COMPARED.iter().any(|c| text.contains(c));
            for (button, _) in STYLES.iter().filter(|b| !compared || b.0 == HIGHLIGHTER).copied() {
                let change = page.press(button);
                // `~~` has no place next to `~`.
                if (compared || button == STRIKE && text.contains("6~")) && change.is_err() {
                    continue;
                }
                let change = change.unwrap_or_else(|_| panic!("{button:?} {:?}", write(&text, &selection)));
                let Some(change) = change else { continue };
                let new = apply(&text, &change);
                let after = Page::new(&new, &change.selection);
                let marked = (write(&text, &selection), write(&new, &change.selection));
                assert_ne!(after.pressed(button), page.pressed(button), "{button:?} {marked:?}");
                for (other, _) in STYLES.iter().filter(|b| b.0 != button) {
                    // In code there is no other formatting.
                    if button != CODE {
                        assert_eq!(after.pressed(*other), page.pressed(*other), "{button:?} {other:?} {marked:?}");
                    }
                }
                let again = after.press(button);
                // Next to a comparison the parser may not read the marks around what is left of the highlight.
                if compared && again.is_err() {
                    continue;
                }
                let again = again.unwrap_or_else(|_| panic!("{button:?} twice {marked:?}")).unwrap();
                let last = apply(&new, &again);
                if button == HIGHLIGHTER {
                    assert_eq!((plain(&new), plain(&last)), (plain(&text), plain(&text)), "{marked:?} {last:?}");
                }
                let back = Page::new(&last, &again.selection).pressed(button);
                assert_eq!(back, page.pressed(button), "{button:?} twice {marked:?}");
            }
        }
    }

    /// Correct Markdown: blocks are on after a press for the parser too, and the second press returns the text.
    #[test]
    fn random_blocks() {
        const PIECES: [&str; 16] = [
            "\n> [!NOTE]\n> юя\n\n",
            "абв\n",
            "абв\nгд\n",
            "\n",
            "\n",
            "\n# еж\n",
            "\nзи\n===\n\n",
            "- кл\n",
            "- мн\n  - оп\n",
            "\n1. рс\n\n   ту\n",
            "\n> фх\n> - цч\n\n",
            "\n```\nшщ\n\n  эю\n```\n",
            "\n|я|а|\n|-|-|\n|б||\n\n",
            "\n---\n\n",
            "- [ ] вг\n",
            "\nде\n: жз\n\n  ик\n",
        ];
        let mut random = random();
        for _ in 0..2_000 {
            let text: String = (0..random(6) + 1).map(|_| PIECES[random(PIECES.len())]).collect();
            let eol = ["\n", "\r", "\r\n"][random(3)];
            let text = text.replace('\n', eol);
            let selection = random_selection(&text, &mut random);
            let page = Page::new(&text, &selection);
            for button in [Heading(2), Quote, CodeBlock] {
                // The end of a selection after a marker that goes away would be at the start of the line, not in it.
                let end = selection[0].end() as usize;
                let letter = text.encode_utf16().nth(end.max(1) - 1).is_some_and(|u| u > 127);
                if page.pressed(button) || selection.len() > 1 || !(selection[0].is_empty() || letter) {
                    continue;
                }
                let Some(change) = page.press(button).unwrap() else { continue };
                let new = apply(&text, &change);
                let after = Page::new(&new, &change.selection);
                let marked = (write(&text, &selection), write(&new, &change.selection));
                assert!(after.pressed(button), "{button:?} {marked:?}");
                assert_eq!(
                    selected_letters(&new, &change.selection),
                    selected_letters(&text, &selection),
                    "{marked:?}"
                );
                if button == CodeBlock || button == Quote && !text.contains('>') {
                    let again = after.press(button).unwrap().unwrap();
                    assert_eq!((&apply(&new, &again), &again.selection), (&text, &selection), "{button:?} {marked:?}");
                }
            }
        }
    }
}
