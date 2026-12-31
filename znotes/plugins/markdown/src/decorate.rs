//! How a document looks in the editor when it is formatted in place: what is styled, what is hidden and where a widget
//! stands. No AppKit and no host here.
//!
//! Only what the parser recognized is hidden, and only when its marks are in the text where they should be. Everything
//! else stays as it is in the source.

use crate::alert::Alert;
use crate::diagram_wire::Language;
use crate::directives;
use crate::dsl_blocks::Fences;
use crate::html::{code_language, diagram_language, diagram_text};
use crate::look::{self, Hang, Lines};
use crate::parse::{
    heading_name, is_note, note_address, note_back_address, note_label, parse, plain_text, SourceMap, HIGHLIGHT,
    SUBSCRIPT, SUPERSCRIPT,
};
use crate::rows::rows;
use crate::table::{self, Table};
use comrak::arena_tree::NodeEdge;
use comrak::nodes::{AstNode, NodeCodeBlock, NodeHeading, NodeLink, NodeTaskItem, NodeValue, TableAlignment};
use comrak::Arena;
use core::cmp::Reverse;
use core::ops::{Range, RangeInclusive};
use std::sync::Arc;
use znotes_plugin::sys::{ZN_TABLE_ALIGN_CENTER, ZN_TABLE_ALIGN_LEFT, ZN_TABLE_ALIGN_NONE, ZN_TABLE_ALIGN_RIGHT};
use znotes_plugin::Range16;

type Bytes = Range<usize>;

/// Deeper quotes look like this one.
const DEEPEST_QUOTE: usize = 8;
/// Items inside more others than this one have no indent of their own.
const DEEPEST_ITEM: usize = 16;
/// znotes shows longer lines (UTF-16 units) without decorations.
const LONGEST_LINE: u32 = 10_000;

#[derive(Debug, Clone, PartialEq)]
pub struct Decoration {
    pub range: Range16,
    pub what: What,
    /// The source is shown while the cursor is in this range, its ends included. `None`: in the line of the decoration.
    /// Only for what replaces the source: `Hide` and `Widget`.
    pub reveal: Option<Range16>,
    /// A block that is not in a list or a quote: it may be wider than the column of text.
    pub wide: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub enum What {
    Style(Style),
    /// Text of a block of code in a language: `Style::Mono` and, in znotes that can do it, its colors.
    Syntax(Syntax),
    Block(Block),
    /// The room of whole lines, an empty one with its line break.
    Lines(Lines),
    /// All of a list item, a definition or a footnote, or one more line of them: what is to the left of the text.
    Hang(Hang),
    /// Marks. Never more than a part of one line, without its line break.
    Hide,
    /// `[!NOTE]` before a title: seen in znotes that has no colors for it.
    HideAlert,
    /// The mark of a task or a definition, and the spaces after any mark of a list but one. They are seen in znotes that
    /// cannot put them to the left of the text.
    HideMarker,
    /// Stands in place of the source. Also inside one line.
    Widget(Widget),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Syntax {
    /// The lines between the fences, without the last line break.
    pub code: Range16,
    /// The first word after the fence.
    pub language: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Style {
    Bold,
    Italic,
    Strike,
    Highlight,
    Superscript,
    Subscript,
    /// Code in a line.
    Code,
    /// Text of a block of code.
    Mono,
    /// The text of a link, without its address.
    Link,
    Heading(u8),
    /// `:` before a definition.
    Marker,
    /// What the author wrote after `[!NOTE]`.
    AlertTitle(Alert),
    /// All of a quote.
    Quote,
    /// All of an alert that is in a quote: it does not look like the quote.
    AlertInQuote,
}

/// Whole lines.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Block {
    /// One bar. A quote inside a quote is one more block.
    Quote,
    /// A quote with its color.
    Alert(Alert),
    Code,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Widget {
    /// `[ ]` or `[x]`.
    CheckBox {
        checked: bool,
    },
    /// The mark of a list in place of `-`, `*` or `+`. 0: the list is not in another one.
    Bullet(u8),
    Rule,
    /// The name of an alert in place of `[!NOTE]`.
    Alert(Alert),
    /// The emoji in place of its `:name:`.
    Emoji(String),
    /// An image alone in its line.
    Image {
        url: String,
        title: String,
        alt: String,
    },
    /// Its lines without the last line break. What is styled and hidden in the cells follows.
    Table(Arc<znotes_plugin::Table>),
    /// A block of code that is drawn, with its fences.
    Diagram {
        language: Language,
        text: Arc<str>,
    },
}

/// The cells of a table as znotes takes them.
fn grid(table: Table) -> znotes_plugin::Table {
    let align = |a: &TableAlignment| match a {
        TableAlignment::None => ZN_TABLE_ALIGN_NONE,
        TableAlignment::Left => ZN_TABLE_ALIGN_LEFT,
        TableAlignment::Center => ZN_TABLE_ALIGN_CENTER,
        TableAlignment::Right => ZN_TABLE_ALIGN_RIGHT,
    };
    let aligns = table.align.iter().map(align).collect();
    let cell = |c: table::Cell| znotes_plugin::TableCell { place: c.place, range: c.range, missing: c.missing };
    znotes_plugin::Table { aligns, cells: table.rows.into_iter().flatten().map(cell).collect() }
}

#[cfg(test)]
pub fn decorations(text: &str) -> Vec<Decoration> {
    decorations_with(text, &mut Fences::new())
}

/// Decorations in the order of the text, outer ones first. `fences`: which of the blocks `dsl` are diagrams.
pub fn decorations_with(text: &str, fences: &mut Fences) -> Vec<Decoration> {
    let arena = Arena::new();
    let root = parse(&arena, text);
    fences.settle(root, text);
    let mut page = Page::new(text);
    page.containers(root);
    page.rows(root);
    page.nodes(root);
    page.out.sort_by_key(|d| (d.range.start, Reverse(d.range.end())));
    page.out
}

/// The address of the link at an offset of the text, its ends included. A reference to a footnote leads to its text, and
/// all of that text without its own links leads back.
pub fn link_at(text: &str, offset: u32) -> Option<String> {
    let arena = Arena::new();
    let root = parse(&arena, text);
    let map = SourceMap::new(text);
    let mut found = None;
    for n in root.descendants() {
        let data = n.data.borrow();
        let url = match &data.value {
            NodeValue::Link(l) => l.url.clone(),
            NodeValue::FootnoteReference(f) => note_address(&f.name),
            NodeValue::FootnoteDefinition(f) if f.total_references > 0 => note_back_address(&f.name),
            _ => continue,
        };
        let r = map.range(data.sourcepos);
        if r.start > offset {
            break;
        }
        if offset <= r.end() {
            found = Some(url);
        }
    }
    found
}

struct Line {
    /// Without the line break.
    text: Bytes,
    /// After the marks of quotes and lists.
    content: usize,
    /// A list item, a definition or a footnote starts here.
    item: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Marker {
    Quote,
    Item,
    /// With a check box, and where that ends.
    Task(usize),
    Details,
    Note,
}

/// Where a container starts.
struct Start {
    /// Lines.
    first: usize,
    last: usize,
    bytes: Bytes,
    marker: Marker,
}

/// A quote, a list item, a definition or a footnote, open at the current line.
struct Container {
    last: usize,
    /// Columns before the text of an item. `None`: a quote.
    indent: Option<usize>,
    /// An item of a list.
    list: bool,
}

/// A place in a line and its column: a tab goes to the next multiple of four, and a mark can take a part of it.
#[derive(Clone, Copy)]
struct Cursor<'a> {
    bytes: &'a [u8],
    at: usize,
    column: usize,
}

impl Cursor<'_> {
    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.at).copied()
    }

    /// Goes over spaces, no more than `most` columns. Returns how many there were.
    fn spaces(&mut self, most: usize) -> usize {
        let from = self.column;
        while self.column - from < most {
            match self.peek() {
                Some(b' ') => {
                    self.at += 1;
                    self.column += 1;
                }
                Some(b'\t') => {
                    let width = 4 - self.column % 4;
                    let left = most - (self.column - from);
                    self.at += usize::from(width <= left);
                    self.column += width.min(left);
                }
                _ => break,
            }
        }
        self.column - from
    }

    fn skip(&mut self, bytes: usize) {
        self.at += bytes;
        self.column += bytes;
    }

    /// `>` and one space after it.
    fn quote(&mut self) -> Bytes {
        let start = self.at;
        self.skip(1);
        self.spaces(1);
        start..self.at
    }

    /// The marker of a list item or a definition and the spaces after it. Returns the width of both.
    fn item(&mut self) -> usize {
        let digits = self.bytes[self.at..].iter().take_while(|b| b.is_ascii_digit()).count();
        self.skip(digits + 1);
        let mut text = *self;
        let spaces = text.spaces(5);
        if (1..5).contains(&spaces) && text.peek().is_some() {
            *self = text;
            digits + 1 + spaces
        } else {
            // An empty item, or one that starts with indented code.
            self.spaces(1);
            digits + 2
        }
    }

    /// `[^name]:` and all the spaces after it. The next lines have the same indent whatever the name is.
    fn note(&mut self) -> usize {
        let label = core::str::from_utf8(&self.bytes[self.at..]).ok().and_then(note_label);
        self.skip(label.unwrap_or(0));
        self.spaces(usize::MAX);
        4
    }

    /// Goes over what a line of an open container starts with. `false`: the line has nothing of it.
    fn enter(&mut self, container: &Container, hide: &mut impl FnMut(Bytes)) -> bool {
        let mut next = *self;
        let inside = match container.indent {
            Some(indent) => next.spaces(indent) == indent,
            None => next.spaces(4) < 4 && next.peek() == Some(b'>'),
        };
        if inside {
            *self = next;
            if container.indent.is_none() {
                hide(self.quote());
            }
        }
        inside
    }
}

struct Page<'a> {
    text: &'a str,
    map: SourceMap,
    lines: Vec<Line>,
    out: Vec<Decoration>,
    /// In the grids so far, with the first one over the limit.
    cells: usize,
}

impl<'a> Page<'a> {
    fn new(text: &'a str) -> Page<'a> {
        let map = SourceMap::new(text);
        let ends = map.lines.iter().skip(1).copied().chain([text.len()]);
        let lines = map.lines.iter().zip(ends).map(|(&start, end)| {
            let len = text[start..end].trim_end_matches(['\r', '\n']).len();
            Line { text: start..start + len, content: start, item: false }
        });
        let lines = lines.collect();
        Page { text, map, lines, out: Vec::new(), cells: 0 }
    }

    fn add(&mut self, r: Bytes, what: What, reveal: Option<Bytes>) {
        if !r.is_empty() {
            let reveal = reveal.map(|r| self.map.index.range16(r));
            self.out.push(Decoration { range: self.map.index.range16(r), what, reveal, wide: false });
        }
    }

    /// The same for a whole block of the document.
    fn add_block(&mut self, r: Bytes, what: What, node: &'a AstNode<'a>) {
        self.add(r, what, None);
        if let Some(last) = self.out.last_mut() {
            last.wide = is_outer(node);
        }
    }

    fn style(&mut self, r: Bytes, style: Style) {
        self.add(r, What::Style(style), None);
    }

    fn hide(&mut self, r: Bytes) {
        self.add(r, What::Hide, None);
    }

    fn line_at(&self, at: usize) -> usize {
        self.map.lines.partition_point(|l| *l <= at) - 1
    }

    fn trim(&self, r: Bytes) -> Bytes {
        let text = &self.text[r.clone()];
        let start = r.end - text.trim_start().len();
        start..(r.start + text.trim_end().len()).max(start)
    }

    /// A line without the marks of quotes and lists and without spaces around.
    fn content(&self, line: usize) -> Bytes {
        let l = &self.lines[line];
        self.trim(l.content.min(l.text.end)..l.text.end)
    }

    // ---- Quotes and lists ----------------------------------------------------------------------------------

    /// Hides `>` and finds where the content of every line starts. The parser gives only the first `>` of a quote. The
    /// others are found by its own rules: in `> a` and `     > b` the second `>` is text.
    fn containers(&mut self, root: &'a AstNode<'a>) {
        let mut starts = Vec::new();
        for n in root.descendants() {
            let data = n.data.borrow();
            let at = data.sourcepos;
            let marker = match data.value {
                NodeValue::BlockQuote | NodeValue::Alert(_) => Marker::Quote,
                // The box may be in the line after the mark: then the mark is shown as one of any other item.
                NodeValue::TaskItem(ref t) if t.symbol_sourcepos.start.line == at.start.line => {
                    self.check_box(t).map_or(Marker::Item, |r| Marker::Task(r.end))
                }
                NodeValue::TaskItem(_) | NodeValue::Item(_) => Marker::Item,
                NodeValue::DescriptionDetails => Marker::Details,
                NodeValue::FootnoteDefinition(_) => Marker::Note,
                _ => continue,
            };
            let (first, last) = (at.start.line - 1, at.end.line.max(at.start.line) - 1);
            starts.push(Start { first, last, bytes: self.map.bytes(at), marker });
        }
        let mut starts = starts.into_iter().peekable();
        let mut open: Vec<Container> = Vec::new();
        for number in 0..self.lines.len() {
            while open.last().is_some_and(|c| c.last < number) {
                open.pop();
            }
            if open.is_empty() && starts.peek().is_none() {
                break;
            }
            let line = self.lines[number].text.clone();
            // A byte order mark is not a part of the first line.
            let start = line.start + if self.text[line.clone()].starts_with('\u{feff}') && number == 0 { 3 } else { 0 };
            let mut cursor = Cursor { bytes: &self.text.as_bytes()[..line.end], at: start, column: 0 };
            // Marks next to each other are hidden as one.
            let mut marks: Vec<Bytes> = Vec::new();
            let mut hide = |r: Bytes| match marks.last_mut() {
                Some(last) if last.end == r.start => last.end = r.end,
                _ => marks.push(r),
            };
            // A line may leave out the marks of the inner containers: it goes on with their paragraph.
            let entered = open.iter().all(|c| cursor.enter(c, &mut hide));
            let is_inside = open.iter().any(|c| c.indent.is_some());
            let units = |at: usize| self.map.index.range16(line.start..at).len;
            let mut found: Vec<(Bytes, What)> = Vec::new();
            while let Some(Start { last, bytes, marker, .. }) = starts.next_if(|s| s.first == number) {
                let offset = cursor.spaces(usize::MAX);
                let at = bytes.start;
                cursor.at = at;
                self.lines[number].item |= marker != Marker::Quote;
                let indent = match marker {
                    Marker::Quote => {
                        hide(cursor.quote());
                        None
                    }
                    Marker::Item | Marker::Task(_) | Marker::Details => Some(offset + cursor.item()),
                    Marker::Note => Some(cursor.note()),
                };
                if marker != Marker::Quote {
                    let depth = open.iter().filter(|c| c.indent.is_some()).count();
                    let indent = match marker {
                        _ if depth >= DEEPEST_ITEM => 0.0,
                        Marker::Details => look::DETAILS_INDENT,
                        Marker::Note => look::NOTE_INDENT,
                        _ => look::ITEM_INDENT,
                    };
                    if indent > 0.0 || !found.iter().any(|f| matches!(f.1, What::Hang(_))) {
                        let end = bytes.end.min(self.text.len());
                        let text_at = match marker {
                            // With the space after it.
                            Marker::Task(end) => end + usize::from(self.text[end..line.end].starts_with([' ', '\t'])),
                            _ => cursor.at,
                        };
                        found.push((at..end, What::Hang(Hang { indent, chars: units(text_at) })));
                    }
                    let source = &self.text[at..cursor.at];
                    let mark = source.trim_end().len();
                    match marker {
                        Marker::Task(_) => found.push((at..cursor.at, What::HideMarker)),
                        // A line of nothing but `:` stays: without it nothing would be left of the line.
                        Marker::Details
                            if source.starts_with(':') && !self.text[cursor.at..line.end].trim().is_empty() =>
                        {
                            found.push((at..cursor.at, What::HideMarker));
                        }
                        Marker::Item => {
                            if source.starts_with(['-', '*', '+']) {
                                let level = open.iter().filter(|c| c.list).count().min(look::BULLETS.len() - 1);
                                found.push((at..at + mark, What::Widget(Widget::Bullet(level as u8))));
                            }
                            found.push(((at + mark + 1).min(cursor.at)..cursor.at, What::HideMarker));
                        }
                        _ => {}
                    }
                }
                open.push(Container { last, indent, list: matches!(marker, Marker::Item | Marker::Task(_)) });
            }
            if is_inside && !self.lines[number].item {
                // A paragraph goes on in a line with fewer spaces; those are not seen on the page.
                let text = &self.text[cursor.at..line.end];
                let spaces = if entered { 0 } else { text.len() - text.trim_start().len() };
                let at = cursor.at + spaces;
                if at > line.start && !text.trim().is_empty() {
                    found.push((at..line.end, What::Hang(Hang { indent: 0.0, chars: units(at) })));
                }
            }
            self.lines[number].content = cursor.at;
            found.into_iter().for_each(|(r, what)| self.add(r, what, None));
            marks.into_iter().for_each(|m| self.hide(m));
        }
    }

    /// `[ ]` or `[x]` of a task.
    fn check_box(&self, task: &NodeTaskItem) -> Option<Bytes> {
        let symbol = self.map.bytes(task.symbol_sourcepos);
        let r = symbol.start.saturating_sub(1)..symbol.end + 1;
        matches!(self.text.get(r.clone()), Some("[ ]" | "[x]" | "[X]")).then_some(r)
    }

    /// Before the blocks: where both start in one place, the lines are around them.
    fn rows(&mut self, root: &'a AstNode<'a>) {
        let ends: Vec<usize> = self.lines.iter().map(|l| l.text.end).collect();
        let is_blank = |line: usize| !self.lines[line].item && self.content(line).is_empty();
        for (r, lines) in rows(root, &self.map, &ends, is_blank) {
            self.add(r, What::Lines(lines), None);
        }
    }

    // ---- Everything else -----------------------------------------------------------------------------------

    fn nodes(&mut self, root: &'a AstNode<'a>) {
        let mut quotes = 0;
        // The table whose cells are looked through, and the backslashes in them.
        let mut grid: Option<(&'a AstNode<'a>, Vec<Range16>)> = None;
        let mut edges = root.traverse();
        while let Some(edge) = edges.next() {
            let node = match edge {
                NodeEdge::Start(n) => n,
                NodeEdge::End(n) => {
                    quotes -= usize::from(matches!(n.data.borrow().value, NodeValue::BlockQuote | NodeValue::Alert(_)));
                    if let Some((_, escapes)) = grid.take_if(|g| n.same_node(g.0)) {
                        self.hide_escapes(escapes);
                    }
                    continue;
                }
            };
            let data = node.data.borrow();
            let bytes = self.map.bytes(data.sourcepos);
            let r = bytes.start.min(self.text.len())..bytes.end.min(self.text.len());
            match &data.value {
                NodeValue::BlockQuote => {
                    quotes += 1;
                    if quotes <= DEEPEST_QUOTE {
                        self.add(r.clone(), What::Block(Block::Quote), None);
                        self.style(r, Style::Quote);
                    }
                }
                NodeValue::Alert(a) => {
                    let alert = Alert::new(a.alert_type);
                    quotes += 1;
                    if quotes <= DEEPEST_QUOTE {
                        self.add(r.clone(), What::Block(Block::Alert(alert)), None);
                        if quotes > 1 {
                            self.style(r.clone(), Style::AlertInQuote);
                        }
                    }
                    self.alert(r.start, alert);
                }
                NodeValue::Heading(h) => self.heading(r, h, heading_name(node, self.text, &self.map.lines)),
                NodeValue::CodeBlock(c) => self.code_block(r, c, node),
                NodeValue::ThematicBreak(_) => {
                    let r = self.trim(r);
                    self.add(r, What::Widget(Widget::Rule), None);
                }
                NodeValue::TaskItem(t) => {
                    if let Some(r) = self.check_box(t) {
                        self.add(r, What::Widget(Widget::CheckBox { checked: t.symbol.is_some() }), None);
                    }
                }
                NodeValue::DescriptionTerm => self.style(r, Style::Bold),
                NodeValue::DescriptionDetails if self.text[r.clone()].starts_with(':') => {
                    self.style(r.start..r.start + 1, Style::Marker);
                }
                NodeValue::FootnoteDefinition(f) => {
                    if let Some(n) = note_label(&self.text[r.clone()]) {
                        self.note(r.start..r.start + n, "]:", f.total_references > 0);
                    }
                }
                NodeValue::FootnoteReference(_) if is_note(&self.text[r.clone()]) => self.note(r, "]", true),
                NodeValue::Strong(_) => self.framed(r, &["**", "__"], Style::Bold),
                NodeValue::Emph(_) => self.framed(r, &["*", "_"], Style::Italic),
                NodeValue::Strikethrough(_) => self.framed(r, &["~~"], Style::Strike),
                NodeValue::Highlight => self.framed(r, &[HIGHLIGHT], Style::Highlight),
                NodeValue::Superscript => self.framed(r, &[SUPERSCRIPT], Style::Superscript),
                NodeValue::Subscript => self.framed(r, &[SUBSCRIPT], Style::Subscript),
                NodeValue::ShortCode(s) => {
                    let source = self.text.get(r.clone()).and_then(|t| t.strip_prefix(':')?.strip_suffix(':'));
                    if source == Some(&s.code) {
                        self.add(r, What::Widget(Widget::Emoji(s.emoji.clone())), None);
                    }
                }
                NodeValue::Code(c) => self.framed(r, &[&"`".repeat(c.num_backticks)], Style::Code),
                NodeValue::Link(l) => self.link(r, l, node),
                NodeValue::Image(_) | NodeValue::Table(_) => {
                    if let NodeValue::Image(l) = &data.value {
                        self.image(r, l, node);
                    } else if let Some(escapes) = self.table(node) {
                        grid = Some((node, escapes));
                        continue;
                    }
                    // Nothing inside is formatted.
                    edges.by_ref().find(|e| matches!(e, NodeEdge::End(n) if n.same_node(node)));
                }
                _ => {}
            }
        }
    }

    /// Puts a grid in place of a table. Returns the backslashes in its cells. `None`: it stays as it is.
    fn table(&mut self, node: &'a AstNode<'a>) -> Option<Vec<Range16>> {
        // The first grid over the limit closes the list: a smaller one after it stays the source, too. Tables that are
        // shown as the source anyway do not count.
        if self.cells > table::MOST_CELLS_IN_ALL {
            return None;
        }
        let table = Table::new(self.text, &self.map, node)?;
        self.cells += table.rows.len() * table.align.len();
        if self.cells > table::MOST_CELLS_IN_ALL {
            return None;
        }
        let (range, escapes) = (table.range(), table.escapes());
        let what = What::Widget(Widget::Table(Arc::new(grid(table))));
        self.out.push(Decoration { range, what, reveal: None, wide: is_outer(node) });
        Some(escapes)
    }

    /// `\|` of a cell looks like `|`. In the address of a link it is hidden already.
    fn hide_escapes(&mut self, escapes: Vec<Range16>) {
        let Some(first) = escapes.first() else { return };
        let hides = self.out.iter().rev().take_while(|d| !matches!(d.what, What::Widget(Widget::Table(_))));
        let mut hidden: Vec<Range16> = hides.filter(|d| d.what == What::Hide).map(|d| d.range).collect();
        hidden.retain(|h| h.end() > first.start);
        hidden.sort_unstable_by_key(|h| h.start);
        for e in escapes {
            let next = hidden.partition_point(|h| h.end() <= e.start);
            if hidden.get(next).is_none_or(|h| h.start >= e.end()) {
                self.out.push(Decoration { range: e, what: What::Hide, reveal: None, wide: false });
            }
        }
    }

    /// `[!NOTE]` in the line of the first `>` of an alert, and the title after it.
    fn alert(&mut self, at: usize, alert: Alert) {
        let line = self.content(self.line_at(at));
        let Some(mark) = alert.mark(&self.text[line.clone()]) else { return };
        let title = self.trim(line.start + mark..line.end);
        if title.is_empty() {
            self.add(line.start..line.start + mark, What::Widget(Widget::Alert(alert)), None);
        } else {
            self.add(line.start..title.start, What::HideAlert, None);
            self.style(title, Style::AlertTitle(alert));
        }
    }

    /// `[^name]` or `[^name]:`. `leads`: there is where to go from it.
    fn note(&mut self, r: Bytes, close: &str, leads: bool) {
        let name = r.start + 2..r.end - close.len();
        self.style(r.clone(), Style::Superscript);
        if leads {
            self.style(name.clone(), Style::Link);
        }
        self.hide(r.start..name.start);
        self.hide(name.end..r.end);
    }

    /// `name`: its `{#name}`, not a part of the text.
    fn heading(&mut self, r: Bytes, h: &NodeHeading, name: Option<Bytes>) {
        let (first, last) = (self.line_at(r.start), self.line_at(r.end));
        self.style(r.clone(), Style::Heading(h.level));
        if h.setext {
            let line = self.content(last);
            if last > first && self.text[line.clone()].bytes().all(|b| matches!(b, b'=' | b'-')) {
                let whole = self.lines[first].text.start..self.lines[last].text.end;
                self.add(line, What::Hide, Some(whole));
            }
            if let Some(name) = name {
                let line = self.content(self.line_at(name.start)).start;
                self.hide(line + self.text[line..name.start].trim_end().len()..name.end);
            }
            return;
        }
        let r = self.trim(r);
        let hashes = r.start + self.text[r.clone()].bytes().take_while(|b| *b == b'#').count();
        let mut text = self.trim(hashes..r.end);
        if h.closed {
            text.end = text.start + self.text[text.clone()].trim_end_matches('#').trim_end().len();
        }
        if let Some(name) = name {
            text = self.trim(text.start..name.start);
        }
        // An empty heading would look like an empty line.
        if !text.is_empty() {
            self.hide(r.start..text.start);
            self.hide(text.end..r.end);
        }
    }

    fn code_block(&mut self, r: Bytes, c: &NodeCodeBlock, node: &'a AstNode<'a>) {
        let (first, last) = (self.line_at(r.start), self.line_at(r.end));
        let mut text = What::Style(Style::Mono);
        if c.fenced {
            let end = self.content(last);
            let marks = &self.text[end.clone()];
            let fence = marks.bytes().all(|b| b == c.fence_char) || directives::is_end(marks);
            let fence = fence && end.len() >= c.fence_length;
            // Without the closing line this is not finished: shown as it is.
            if !c.closed || last == first || !fence {
                return;
            }
            let whole = self.lines[first].text.start..self.lines[last].text.end;
            // Before what is hidden in the same place: that is for the source.
            if let Some(diagram) = self.diagram(first..=last, c, node) {
                // The mark of an item and the bar of a quote that start in the first line stay beside the diagram.
                let start = if is_outer(node) { whole.start } else { self.lines[first].content };
                self.add(start..whole.end, What::Widget(diagram), Some(whole.clone()));
                if let Some(widget) = self.out.last_mut() {
                    widget.wide = is_outer(node);
                }
            }
            let start = self.trim(r.start..self.lines[first].text.end);
            self.add(start, What::Hide, Some(whole.clone()));
            self.add(end, What::Hide, Some(whole));
            let language = code_language(c);
            if !language.is_empty() && last > first + 1 {
                let code = self.lines[first + 1].text.start..self.lines[last - 1].text.end;
                text = What::Syntax(Syntax { code: self.map.index.range16(code), language: language.to_string() });
            }
        }
        self.add_block(r.clone(), What::Block(Block::Code), node);
        self.add(r, text, None);
    }

    /// `None`: the block stays code. In a footnote and a definition it does too.
    fn diagram(&self, lines: RangeInclusive<usize>, c: &NodeCodeBlock, node: &'a AstNode<'a>) -> Option<Widget> {
        let language = diagram_language(c).filter(|_| is_in_lists_and_quotes(node))?;
        let short = |l: usize| self.map.index.range16(self.lines[l].text.clone()).len <= LONGEST_LINE;
        lines.into_iter().all(short).then(|| Widget::Diagram { language, text: diagram_text(c).into() })
    }

    /// Text between two equal marks.
    fn framed(&mut self, r: Bytes, marks: &[&str], style: Style) {
        let source = &self.text[r.clone()];
        let Some(mark) = marks.iter().find(|m| source.starts_with(**m)) else { return };
        if source.len() <= 2 * mark.len() || !source.ends_with(mark) {
            return;
        }
        let mut inner = r.start + mark.len()..r.end - mark.len();
        // One space on both sides belongs to the marks of code. The one before a mark that starts its line does not: it
        // is a part of `> ` or of the indent.
        let text = &self.text[inner.clone()];
        let spaces = text.starts_with(' ') && text.ends_with(' ') && !text.trim().is_empty();
        if style == Style::Code && spaces && inner.end > self.content(self.line_at(inner.end)).start {
            inner = inner.start + 1..inner.end - 1;
        }
        self.style(r.clone(), style);
        self.hide(r.start..inner.start);
        self.hide(inner.end..r.end);
    }

    fn link(&mut self, r: Bytes, l: &NodeLink, node: &'a AstNode<'a>) {
        let source = &self.text[r.clone()];
        // Without a text there would be nothing left to see.
        let Some(last) = node.last_child().filter(|_| !blank(node)) else { return };
        let end = self.map.bytes(last.data.borrow().sourcepos).end;
        if source.starts_with('<') && source.ends_with('>') && source.len() > 2 {
            self.style(r.start + 1..r.end - 1, Style::Link);
            self.hide(r.start..r.start + 1);
            self.hide(r.end - 1..r.end);
        } else if let Some(tail) = self.bracketed("[", &r, end, l) {
            self.style(r.start + 1..end, Style::Link);
            self.hide(r.start..r.start + 1);
            self.hide_lines(tail..r.end);
        } else if l.reference.is_none() && end == r.end && !source.starts_with('[') {
            // An address by itself has no marks.
            self.style(r, Style::Link);
        }
    }

    /// Where `](address)`, `][name]`, `][]` or `]` of a link or an image starts. `end`: of its text.
    fn bracketed(&self, open: &str, r: &Bytes, end: usize, l: &NodeLink) -> Option<usize> {
        let close = r.end - self.text.get(end..r.end)?.trim_start().len();
        // The bracket can be in the next line, after the marks of a quote.
        let close = close.max(self.content(self.line_at(close)).start);
        let tail = self.text.get(close..r.end)?;
        let marks = match tail.strip_prefix(']')? {
            "" => l.reference.is_some(),
            t if l.reference.is_some() => t.starts_with('[') && t.ends_with(']'),
            t => t.starts_with('(') && t.ends_with(')'),
        };
        (marks && end > r.start && self.text[r.clone()].starts_with(open)).then_some(close)
    }

    /// Hides a range by lines. Marks of quotes in it are hidden already, and the indent of a line stays.
    fn hide_lines(&mut self, r: Bytes) {
        let first = self.line_at(r.start);
        for line in first..=self.line_at(r.end) {
            let content = self.content(line);
            let start = if line == first { r.start } else { content.start };
            self.hide(start..content.end.min(r.end).max(start));
        }
    }

    fn image(&mut self, r: Bytes, l: &NodeLink, node: &'a AstNode<'a>) {
        let line = self.line_at(r.start);
        let alone = !self.lines[line].item && self.content(line) == r;
        let Some(paragraph) = node.parent().filter(|p| matches!(p.data.borrow().value, NodeValue::Paragraph)) else {
            return;
        };
        if !alone {
            return;
        }
        let end = node.last_child().map_or(r.start + 2, |c| self.map.bytes(c.data.borrow().sourcepos).end);
        if self.bracketed("![", &r, end, l).is_some() {
            let image = Widget::Image { url: l.url.clone(), title: l.title.clone(), alt: plain_text(node, false) };
            self.add_block(r, What::Widget(image), paragraph);
        }
    }
}

/// A block of the document itself, not of a list or a quote.
fn is_outer<'a>(node: &'a AstNode<'a>) -> bool {
    node.parent().is_some_and(|p| matches!(p.data.borrow().value, NodeValue::Document))
}

/// There is nothing around a block but lists and quotes, or nothing at all.
fn is_in_lists_and_quotes<'a>(node: &'a AstNode<'a>) -> bool {
    node.ancestors().skip(1).all(|n| {
        matches!(
            n.data.borrow().value,
            NodeValue::Document
                | NodeValue::BlockQuote
                | NodeValue::Alert(_)
                | NodeValue::List(_)
                | NodeValue::Item(_)
                | NodeValue::TaskItem(_)
        )
    })
}

/// There is nothing in a link but spaces and line breaks.
fn blank<'a>(link: &'a AstNode<'a>) -> bool {
    link.children().all(|c| match &c.data.borrow().value {
        NodeValue::Text(t) => t.trim().is_empty(),
        NodeValue::SoftBreak | NodeValue::LineBreak => true,
        _ => false,
    })
}

#[cfg(test)]
pub mod tests {
    use super::*;

    const EOLS: [&str; 3] = ["\n", "\r", "\r\n"];

    fn units(text: &str, r: Range16) -> String {
        let all: Vec<u16> = text.encode_utf16().collect();
        String::from_utf16(&all[r.start as usize..r.end() as usize]).unwrap()
    }

    fn replaces(d: &Decoration) -> bool {
        matches!(d.what, What::Hide | What::HideAlert | What::HideMarker | What::Widget(_)) && !is_table(d)
    }

    fn is_table(d: &Decoration) -> bool {
        matches!(d.what, What::Widget(Widget::Table(_)))
    }

    /// The text as it is seen when the cursor is somewhere else. Widgets: `☐`, `☑`, `―`, `‹note›` and `{address}`.
    pub fn seen(text: &str) -> String {
        let mut out = text.to_string();
        let index = znotes_plugin::TextIndex::new(text);
        for d in decorations(text).iter().rev().filter(|d| replaces(d) && !is_hanging(d)) {
            let widget = match &d.what {
                What::Widget(Widget::CheckBox { checked }) => if *checked { "☑" } else { "☐" }.to_string(),
                What::Widget(Widget::Rule) => "―".to_string(),
                What::Widget(Widget::Alert(a)) => format!("‹{}›", a.name()),
                What::Widget(Widget::Emoji(emoji)) => emoji.clone(),
                What::Widget(Widget::Image { url, .. }) => format!("{{{url}}}"),
                What::Widget(Widget::Diagram { text, .. }) => format!("<{text}>"),
                _ => String::new(),
            };
            out.replace_range(index.to_utf8(d.range.start)..index.to_utf8(d.range.end()), &widget);
        }
        out
    }

    /// Only znotes that puts marks to the left of the text gets it.
    fn is_hanging(d: &Decoration) -> bool {
        matches!(d.what, What::Hang(_) | What::HideMarker | What::Widget(Widget::Bullet(_)))
    }

    /// Without what only znotes with `decorations.layout` gets.
    fn looks(text: &str) -> Vec<Decoration> {
        let is_new = |d: &Decoration| {
            matches!(d.what, What::Lines(_) | What::Style(Style::Quote | Style::AlertInQuote)) || is_hanging(d)
        };
        decorations(text).into_iter().filter(|d| !is_new(d)).collect()
    }

    /// Styles and blocks with their source.
    pub fn styled(text: &str) -> Vec<(What, String)> {
        looks(text)
            .into_iter()
            .filter(|d| !replaces(d) && !is_table(d))
            .map(|d| (if matches!(d.what, What::Syntax(_)) { MONO } else { d.what }, units(text, d.range)))
            .collect()
    }

    /// The code of the blocks with a language: its name, and what is to be colored.
    fn code(text: &str) -> Vec<(String, String)> {
        let of = |d: Decoration| match d.what {
            What::Syntax(s) => {
                assert!(d.range.start <= s.code.start && s.code.end() <= d.range.end(), "{text:?}");
                Some((s.language, units(text, s.code)))
            }
            _ => None,
        };
        decorations(text).into_iter().filter_map(of).collect()
    }

    /// What is seen and what is styled, the same with every line break.
    #[track_caller]
    fn check(text: &str, after: &str, styles: &[(What, &str)]) {
        for eol in EOLS {
            let with = |s: &str| s.replace('\n', eol);
            assert_eq!(seen(&with(text)), with(after), "{text:?} {eol:?}");
            let want: Vec<_> = styles.iter().map(|(what, s)| (what.clone(), with(s))).collect();
            assert_eq!(styled(&with(text)), want, "{text:?} {eol:?}");
        }
    }

    /// Nothing is hidden.
    #[track_caller]
    fn stays(text: &str, styles: &[(What, &str)]) {
        check(text, text, styles);
    }

    const BOLD: What = What::Style(Style::Bold);
    const ITALIC: What = What::Style(Style::Italic);
    const STRIKE: What = What::Style(Style::Strike);
    const HIGHLIGHTED: What = What::Style(Style::Highlight);
    const MARKER: What = What::Style(Style::Marker);
    const CODE: What = What::Style(Style::Code);
    const MONO: What = What::Style(Style::Mono);
    const LINK: What = What::Style(Style::Link);
    const QUOTE: What = What::Block(Block::Quote);
    const CODE_BLOCK: What = What::Block(Block::Code);

    fn heading(level: u8) -> What {
        What::Style(Style::Heading(level))
    }

    #[test]
    fn headings() {
        for level in 1..=6 {
            let text = "#".repeat(level as usize) + " Привет 😀";
            check(&text, "Привет 😀", &[(heading(level), &text)]);
        }
        check("a\n  ##  b ##  \nc", "a\n  b  \nc", &[(heading(2), "##  b ##  ")]);
        check("# a **b** #c", "a b #c", &[(heading(1), "# a **b** #c"), (BOLD, "**b**")]);
        check("- # a", "- a", &[(heading(1), "# a")]);
        check("\u{feff}# a", "\u{feff}a", &[(heading(1), "# a")]);
        // Nothing would be left to see.
        stays("#\n## ##", &[(heading(1), "#"), (heading(2), "## ##")]);
        stays("#a\n####### b\n\\# c", &[]);
    }

    #[test]
    fn headings_with_an_underline() {
        check("я\n===\nb", "я\n\nb", &[(heading(1), "я\n===")]);
        check(
            "> **a\n> b**\n> ---",
            "a\nb\n",
            &[(QUOTE, "> **a\n> b**\n> ---"), (heading(2), "**a\n> b**\n> ---"), (BOLD, "**a\n> b**")],
        );
    }

    #[test]
    fn bold_italic_strike_and_code() {
        check("я **б в** 😀", "я б в 😀", &[(BOLD, "**б в**")]);
        check("__a__ *b* _c_", "a b c", &[(BOLD, "__a__"), (ITALIC, "*b*"), (ITALIC, "_c_")]);
        check("~~a~~ ~~b~c~~", "a b~c", &[(STRIKE, "~~a~~"), (STRIKE, "~~b~c~~")]);
        check("***a***", "a", &[(ITALIC, "***a***"), (BOLD, "**a**")]);
        check("**a *б* `c`**", "a б c", &[(BOLD, "**a *б* `c`**"), (ITALIC, "*б*"), (CODE, "`c`")]);
        // One space on both sides belongs to the marks.
        check(
            "`` a ` `` `**b**` ` ` ` c`",
            "a ` **b**    c",
            &[(CODE, "`` a ` ``"), (CODE, "`**b**`"), (CODE, "` `"), (CODE, "` c`")],
        );
        check(
            "> **a\n> *b\n> c***",
            "a\nb\nc",
            &[(QUOTE, "> **a\n> *b\n> c***"), (BOLD, "**a\n> *b\n> c***"), (ITALIC, "*b\n> c*")],
        );
    }

    #[test]
    fn highlights() {
        check("я ==б **в**== 😀", "я б в 😀", &[(HIGHLIGHTED, "==б **в**=="), (BOLD, "**в**")]);
        check("> ==a\n> b==", "a\nb", &[(QUOTE, "> ==a\n> b=="), (HIGHLIGHTED, "==a\n> b==")]);
        check(
            "## ==a== [==b==](u)",
            "a b",
            &[(heading(2), "## ==a== [==b==](u)"), (HIGHLIGHTED, "==a=="), (LINK, "==b=="), (HIGHLIGHTED, "==b==")],
        );
        check("сл==о==во |==а==|", "слово |а|", &[(HIGHLIGHTED, "==о=="), (HIGHLIGHTED, "==а==")]);
        check("|==а==|\n|-|", "|а|\n|-|", &[(HIGHLIGHTED, "==а==")]);
        stays("a==b and c==d, x == y, ====\n\n\\==a==", &[]);
    }

    #[test]
    fn scripts() {
        const UP: What = What::Style(Style::Superscript);
        const DOWN: What = What::Style(Style::Subscript);
        check("я H~2~O, x^2^ 😀", "я H2O, x2 😀", &[(DOWN, "~2~"), (UP, "^2^")]);
        check(
            "# a^*b*~c~^\n\n|x^2^|\n|-|",
            "abc\n\n|x2|\n|-|",
            &[(heading(1), "# a^*b*~c~^"), (UP, "^*b*~c~^"), (ITALIC, "*b*"), (DOWN, "~c~"), (UP, "^2^")],
        );
        check("~~H~2~O~~ 2^10 and x^2^", "H2O 2^10 and x2", &[(STRIKE, "~~H~2~O~~"), (DOWN, "~2~"), (UP, "^2^")]);
        stays("2^10 and 3^4, ~5 min and ~10, PATH=~/bin:~/go/bin, ~a b~, \\^a^", &[]);
    }

    #[test]
    fn definitions() {
        let quote = |s| (QUOTE, s);
        check(
            "я **б**\n: в\n:   г",
            "я б\n: в\n:   г",
            &[(BOLD, "я **б**"), (BOLD, "**б**"), (MARKER, ":"), (MARKER, ":")],
        );
        // What is inside, with the indent of the definition.
        let code = "```\n  e\n  ```";
        check(
            &format!("a\n\n: > b\n  > c\n\n  - [ ] d\n\n  {code}"),
            "a\n\n: b\n  c\n\n  - ☐ d\n\n  \n  e\n  ",
            &[(BOLD, "a"), (MARKER, ":"), quote("> b\n  > c"), (CODE_BLOCK, code), (MONO, code)],
        );
        check(
            "b\n:   > c\n    > d\n\n    > e",
            "b\n:   c\n    d\n\n    e",
            &[(BOLD, "b"), (MARKER, ":"), quote("> c\n    > d"), quote("> e")],
        );
        check(
            "> a\n> : > b\n>   > c",
            "a\n: b\n  c",
            &[quote("> a\n> : > b\n>   > c"), (BOLD, "a"), (MARKER, ":"), quote("> b\n>   > c")],
        );
        check(
            "- a\n  : - > b\n      > c",
            "- a\n  : - b\n      c",
            &[(BOLD, "a"), (MARKER, ":"), quote("> b\n      > c")],
        );
        check("a\n: ![b](u)\n\n  ![c](u)", "a\n: ![b](u)\n\n  {u}", &[(BOLD, "a"), (MARKER, ":")]);
        stays("Дистанция\n~ 5 км\n\nb: c", &[]);
    }

    #[test]
    fn footnotes() {
        const UP: What = What::Style(Style::Superscript);
        let quote = |s| (QUOTE, s);
        check(
            "я[^имя] 😀[^1]\n\n[^имя]: б **в**\n\n    г\n[^1]:д",
            "яимя 😀1\n\nимя б в\n\n    г\n1д",
            &[
                (UP, "[^имя]"),
                (LINK, "имя"),
                (UP, "[^1]"),
                (LINK, "1"),
                (UP, "[^имя]:"),
                (LINK, "имя"),
                (BOLD, "**в**"),
                (UP, "[^1]:"),
                (LINK, "1"),
            ],
        );
        // The next lines have four spaces, whatever the name is.
        let code = "```\n      d\n    ```";
        check(
            &format!("[^long-name]: > a\n    > b\n\n    - > c\n      > d\n\n    {code}\n\n    ![e](u)"),
            "long-name a\n    b\n\n    - c\n      d\n\n    \n      d\n    \n\n    {u}",
            &[(UP, "[^long-name]:"), quote("> a\n    > b"), quote("> c\n      > d"), (CODE_BLOCK, code), (MONO, code)],
        );
        check(
            "- [^1]: a\n\n      > b\n      > c",
            "- 1 a\n\n      b\n      c",
            &[(UP, "[^1]:"), quote("> b\n      > c")],
        );
        check(
            "> [^1]:\t> a\n>\t\t> b",
            "1\ta\n\t\tb",
            &[quote("> [^1]:\t> a\n>\t\t> b"), (UP, "[^1]:"), quote("> a\n>\t\t> b")],
        );
        check("[^1]: - [ ] a", "1 - ☐ a", &[(UP, "[^1]:")]);
        check("|[^1]|\n|-|\n\n[^1]: a", "|1|\n|-|\n\n1 a", &[(UP, "[^1]"), (LINK, "1"), (UP, "[^1]:"), (LINK, "1")]);
        stays("a[^нет] [^1]\n\n    [^1]: a", &[(CODE_BLOCK, "[^1]: a"), (MONO, "[^1]: a")]);
    }

    #[test]
    fn names_of_headings() {
        check("### я **б** {#в}", "я б", &[(heading(3), "### я **б** {#в}"), (BOLD, "**б**")]);
        check("# D {#d} #", "D", &[(heading(1), "# D {#d} #")]);
        check("> a\n> b {#s}\n> ===", "a\nb\n", &[(QUOTE, "> a\n> b {#s}\n> ==="), (heading(1), "a\n> b {#s}\n> ===")]);
        stays("a {#b}", &[]);
        check("# {#b}\n## a {b=c}", "{#b}\na {b=c}", &[(heading(1), "# {#b}"), (heading(2), "## a {b=c}")]);
    }

    /// FR-S15 for footnotes: there and back.
    #[test]
    fn links_of_footnotes() {
        let text = "a[^я%] b\n\n[^я%]: c [d](u) e\n\n    f\n\n[^2]: g\n";
        let at = |part: &str| link_at(text, text[..text.find(part).unwrap()].encode_utf16().count() as u32);
        assert_eq!(at("я%] b").as_deref(), Some("#fn:я%25"));
        for part in ["я%]:", "c [", " e\n", "f\n"] {
            assert_eq!(at(part).as_deref(), if part == " e\n" { Some("u") } else { Some("#fnref:я%25") }, "{part}");
        }
        assert_eq!(at("d](").as_deref(), Some("u"));
        assert_eq!((at(" b\n").is_some(), at("b\n"), at("g\n")), (true, None, None));
    }

    #[test]
    fn alerts() {
        let bar = |a| What::Block(Block::Alert(a));
        let title = |a| What::Style(Style::AlertTitle(a));
        for a in Alert::ALL {
            let name = a.name();
            for name in [name.to_string(), name.to_uppercase()] {
                let text = format!("> [!{name}]\n> я 😀\n\nb");
                check(&text, &format!("‹{}›\nя 😀\n\nb", a.name()), &[(bar(a), &text[..text.len() - 3])]);
            }
        }
        // Nothing but the mark; spaces after `>` and after the mark.
        check("> [!TIP]", "‹tip›", &[(bar(Alert::Tip), "> [!TIP]")]);
        check(">[!tIp]  \nb", "‹tip›  \nb", &[(bar(Alert::Tip), ">[!tIp]  ")]);
        check(">    [!TIP]", "   ‹tip›", &[(bar(Alert::Tip), ">    [!TIP]")]);
        // A title is not Markdown.
        let text = "> [!NOTE]  Моя **a** ==b==  \n> **c**";
        let styles = [(bar(Alert::Note), text), (title(Alert::Note), "Моя **a** ==b=="), (BOLD, "**c**")];
        check(text, "Моя **a** ==b==  \nc", &styles);
        // In a list and in quotes, with everything inside.
        let text = "- a\n  > [!CAUTION]\n  > > b\n  >\n  > - [ ] c\n  >\n  > ```\n  > d\n  > ```";
        let (alert, code) = (&text[6..], "```\n  > d\n  > ```");
        let styles = [(bar(Alert::Caution), alert), (QUOTE, "> b"), (CODE_BLOCK, code), (MONO, code)];
        check(text, "- a\n  ‹caution›\n  b\n  \n  - ☐ c\n  \n  \n  d\n  ", &styles);
        check("> > [!TIP]\n> > a", "‹tip›\na", &[(QUOTE, "> > [!TIP]\n> > a"), (bar(Alert::Tip), "> [!TIP]\n> > a")]);
        // Quotes and texts.
        check("> [!NOPE]\n> a", "[!NOPE]\na", &[(QUOTE, "> [!NOPE]\n> a")]);
        check("> a\n> [!NOTE]", "a\n[!NOTE]", &[(QUOTE, "> a\n> [!NOTE]")]);
        stays("[!NOTE]\n\n\\> [!NOTE]", &[]);
    }

    /// The space before the closing mark is a part of the quote or of the indent, not of the code.
    #[test]
    fn code_that_ends_at_the_start_of_a_line() {
        // Found by `random_texts`.
        let quote = ">`    \n> `";
        check(&format!("``\n\n{quote}"), "``\n\n    \n", &[(QUOTE, quote), (CODE, "`    \n> `")]);
        check("> ` a\n> `", " a\n", &[(QUOTE, "> ` a\n> `"), (CODE, "` a\n> `")]);
        check("- ` a\n  `", "-  a\n  ", &[(CODE, "` a\n  `")]);
        check("> ` a\n> b `", "a\nb", &[(QUOTE, "> ` a\n> b `"), (CODE, "` a\n> b `")]);
    }

    #[test]
    fn blocks_of_code() {
        let styles = |s| [(CODE_BLOCK, s), (MONO, s)];
        check("я\n```rust\n**a**\n\n# b\n```\nc", "я\n\n**a**\n\n# b\n\nc", &styles("```rust\n**a**\n\n# b\n```"));
        check("  ~~~~\n  ~~~\n  ~~~~~  ", "  \n  ~~~\n    ", &styles("~~~~\n  ~~~\n  ~~~~~  "));
        check("- ```\n  > a\n  ```", "- \n  > a\n  ", &styles("```\n  > a\n  ```"));
        check("```\n```", "\n", &styles("```\n```"));
        stays("a\n\n    **b**\n\n    > c\n\nd", &styles("**b**\n\n    > c"));
        let quote = "> ```\n> > a\n> ```";
        let code = &quote[2..];
        check(quote, "\n> a\n", &[(QUOTE, quote), (CODE_BLOCK, code), (MONO, code)]);
    }

    #[test]
    fn languages_of_code() {
        for eol in EOLS {
            let check = |text: &str, want: &[(&str, &str)]| {
                let want: Vec<_> = want.iter().map(|(l, s)| (l.to_string(), s.replace('\n', eol))).collect();
                assert_eq!(code(&text.replace('\n', eol)), want, "{text:?} {eol:?}");
            };
            check("я 😀\n```rust\nlet a;\n\nb\n```\nc", &[("rust", "let a;\n\nb")]);
            check("~~~ C++ title=\"a\"\na\n~~~", &[("C++", "a")]);
            check("``` js\n\n```", &[("js", "")]);
            // With the marks of what is around it: znotes takes them out.
            check("> - ```py\n>   a\n>   b\n>   ```", &[("py", ">   a\n>   b")]);
            check("> [!NOTE]\n> ```sql\n> a\n> ```", &[("sql", "> a")]);
            // No language, no code, not finished, or not fenced.
            check("```\na\n```\n\n```js\n```\n\n    js\n\n```js\na", &[]);
            // Drawn: the source of it has one color, but the name is there.
            check("```mermaid\na\n```", &[("mermaid", "a")]);
        }
    }

    /// FR-W2: the marks of a block and the underline of a heading are seen from every line of it.
    #[test]
    fn revealed_ranges() {
        for eol in EOLS {
            let text = "😀\n> ```\n> a\n> ```\n\n- b\n  c\n  ===\n\n**d** [e](u)\n---\n\n***".replace('\n', eol);
            let got: Vec<_> = decorations(&text)
                .into_iter()
                .filter(|d| replaces(d) && !is_hanging(d))
                .map(|d| (units(&text, d.range), d.reveal.map(|r| units(&text, r).replace(eol, "\n"))))
                .collect();
            let code = Some("> ```\n> a\n> ```".to_string());
            let (first, second) = (Some("- b\n  c\n  ===".to_string()), Some("**d** [e](u)\n---".to_string()));
            let want = [
                ("> ", None),
                ("```", code.clone()),
                ("> ", None),
                ("> ", None),
                ("```", code),
                ("===", first),
                ("**", None),
                ("**", None),
                ("[", None),
                ("](u)", None),
                ("---", second),
                ("***", None),
            ];
            assert_eq!(got, want.map(|(s, r)| (s.to_string(), r)), "{eol:?}");
        }
    }

    #[test]
    fn quotes() {
        check("> я\n>б\nв\n\nг", "я\nб\nв\n\nг", &[(QUOTE, "> я\n>б\nв")]);
        check(
            "> > a\n> b\n>\n>> c",
            "a\nb\n\nc",
            &[(QUOTE, "> > a\n> b\n>\n>> c"), (QUOTE, "> a\n> b")]
                .into_iter()
                .chain([(QUOTE, "> c")])
                .collect::<Vec<_>>(),
        );
        check(
            "- a\n\n  > b\n  > - c\n  >   > d",
            "- a\n\n  b\n  - c\n    d",
            &[(QUOTE, "> b\n  > - c\n  >   > d"), (QUOTE, "> d")],
        );
        check("10. > a\n    > b\n    c", "10. a\n    b\n    c", &[(QUOTE, "> a\n    > b\n    c")]);
        // An item that starts with code: its text is two columns from the marker, not six.
        check(
            "-      a\n\n  > b\n  > c",
            "-      a\n\n  b\n  c",
            &[(CODE_BLOCK, " a"), (MONO, " a"), (QUOTE, "> b\n  > c")],
        );
        // A tab after `>` stays: only a part of it belongs to the mark.
        check(
            ">\ta\n>\n>\t\t> b",
            "\ta\n\n\t\t> b",
            &[(QUOTE, ">\ta\n>\n>\t\t> b"), (CODE_BLOCK, "\t> b"), (MONO, "\t> b")],
        );
    }

    /// `>` that goes on with a paragraph is its text.
    #[test]
    fn quotes_that_are_text() {
        check("> > a\n    > b", "a\n    > b", &[(QUOTE, "> > a\n    > b"), (QUOTE, "> a\n    > b")]);
        check(
            "> - > a\n>       > b",
            "- a\n      > b",
            &[(QUOTE, "> - > a\n>       > b"), (QUOTE, "> a\n>       > b")],
        );
        // Not enough spaces for the item, too many for a quote.
        check("12345. > a\n     > b", "12345. a\n     > b", &[(QUOTE, "> a\n     > b")]);
        stays("a \\> b\n\\> c", &[]);
    }

    #[test]
    fn bars_of_deep_quotes() {
        let text = "> ".repeat(12) + "a";
        assert_eq!(seen(&text), "a");
        assert_eq!(styled(&text).len(), DEEPEST_QUOTE);
        assert_eq!(decorations(&text).iter().filter(|d| replaces(d)).count(), 1);
    }

    /// Markers and numbers are always seen.
    #[test]
    fn lists() {
        stays("- a\n* b\n+ c\n\n1. d\n   - e\n2) f\n\n-\n- - g", &[]);
    }

    /// Every line as it is seen without the cursor: what is to the left of the text, `|`, and the text. The number is the
    /// indent of the text, in em.
    #[track_caller]
    fn hangs(text: &str, want: &[(&str, f32)]) {
        for eol in EOLS {
            let text = text.replace('\n', eol);
            let index = znotes_plugin::TextIndex::new(&text);
            let all = decorations(&text);
            let mut start = 0;
            let mut found = Vec::new();
            for line in text.split(eol) {
                let end = start + line.len();
                let place = |d: &Decoration| index.to_utf8(d.range.start)..index.to_utf8(d.range.end());
                let (mut indent, mut chars) = (0.0, 0);
                for d in &all {
                    let r = place(d);
                    if let (What::Hang(h), true) = (&d.what, r.start <= end && r.end > start) {
                        indent += h.indent;
                        chars = if r.start >= start { chars.max(h.chars) } else { chars };
                    }
                }
                let text_at = index.to_utf8(index.to_utf16(start) + chars);
                let mut shown = line.to_string();
                shown.insert(text_at - start, '|');
                let inside = |d: &&Decoration| place(d).start >= start && place(d).end <= end && replaces(d);
                for d in all.iter().rev().filter(inside) {
                    let r = place(d);
                    let new = match &d.what {
                        What::Widget(Widget::Bullet(level)) => look::BULLETS[usize::from(*level)],
                        What::Widget(Widget::CheckBox { .. }) => "☐",
                        _ => "",
                    };
                    let after = usize::from(r.start >= text_at);
                    shown.replace_range(r.start - start + after..r.end - start + after, new);
                }
                found.push((shown, indent));
                start = end + eol.len();
            }
            let same = found.len() == want.len()
                && found.iter().zip(want).all(|(f, w)| f.0 == w.0 && (f.1 - w.1).abs() < 0.001);
            assert!(same, "{text:?}\n{found:?}\n{want:?}");
        }
    }

    #[test]
    fn marks_are_to_the_left_of_the_text() {
        hangs(
            "a\n- b\n  - c\n    * d\n      + e\n  f",
            &[("a|", 0.0), ("• |b", 1.8), ("  ◦ |c", 3.6), ("    ▪ |d", 5.4), ("      ▪ |e", 7.2), ("  |f", 7.2)]
                .map(|(s, i)| if s == "a|" { ("|a", i) } else { (s, i) }),
        );
        // Numbers stay as they are written, and one space is left after a mark.
        hangs("1. a\n10) b\n-   c\n    d", &[("1. |a", 1.8), ("10) |b", 1.8), ("• |c", 1.8), ("    |d", 1.8)]);
        hangs("1. a\n   - b", &[("1. |a", 1.8), ("   ◦ |b", 3.6)]);
        // Two in one line, tabs, and nothing but a mark.
        hangs("- - a\n-\tb\n\t- c\n-", &[("• ◦ |a", 3.6), ("•\t|b", 1.8), ("\t◦ |c", 3.6), ("•|", 1.8)]);
        hangs("- [ ] я 😀\n  1. [x] b", &[("☐ |я 😀", 1.8), ("  ☐ |b", 3.6)]);
        // The box is in the line after the mark.
        hangs("-\n  [ ] a\n\n# b", &[("•|", 1.8), ("  |☐ a", 1.8), ("|", 0.0), ("|b", 0.0)]);
        hangs("1.\n   [ ] a", &[("1.|", 1.8), ("   |☐ a", 1.8)]);
        hangs("> -\n>   [ ] a", &[("•|", 1.8), ("  |☐ a", 1.8)]);
    }

    #[test]
    fn marks_in_quotes_and_quotes_in_items() {
        hangs("> - a\n>   b\n>\n> c", &[("• |a", 1.8), ("  |b", 1.8), ("|", 0.0), ("|c", 0.0)]);
        hangs("- > a\n  > b\n\n  c", &[("• |a", 1.8), ("  |b", 1.8), ("|", 1.8), ("  |c", 1.8)]);
        // Lines of code keep their own spaces, and a paragraph goes on without those of the item.
        hangs(
            "- a\n b\n\n  ```\n    c\n  ```",
            &[("• |a", 1.8), (" |b", 1.8), ("|", 1.8), ("  |", 1.8), ("  |  c", 1.8), ("  |", 1.8)],
        );
    }

    #[test]
    fn definitions_and_footnotes() {
        hangs("a\n: b\n  c\n\nd", &[("|a", 0.0), ("|b", 1.8), ("  |c", 1.8), ("|", 0.0), ("|d", 0.0)]);
        // Something is left of a line with nothing but the mark.
        hangs("a\n:\n\nb", &[("|a", 0.0), (":|", 1.8), ("|", 0.0), ("|b", 0.0)]);
        hangs("a[^1]\n\n[^1]: b\n\n    c", &[("|a1", 0.0), ("|", 0.0), ("1 |b", 1.4), ("|", 1.4), ("    |c", 1.4)]);
    }

    /// The indents end somewhere, and so does the time it takes.
    #[test]
    fn deep_lists() {
        let indent = |text: &str| -> f32 {
            decorations(text).iter().map(|d| if let What::Hang(h) = d.what { h.indent } else { 0.0 }).sum()
        };
        for text in ["- ".repeat(4_000) + "a", (0..200).map(|i| "  ".repeat(i) + "- a\n").collect()] {
            assert!((indent(&text) - DEEPEST_ITEM as f32 * look::ITEM_INDENT).abs() < 0.01);
        }
    }

    #[test]
    fn check_boxes() {
        check("- [ ] я\n- [x] **b**\n  1. [X] c\n- [x]", "- ☐ я\n- ☑ b\n  1. ☑ c\n- ☑", &[(BOLD, "**b**")]);
        check("> * [ ] a", "* ☐ a", &[(QUOTE, "> * [ ] a")]);
        stays("[ ] a\n- [y] b\n- [] c\n- a [ ]\n- \\[ ] d", &[]);
    }

    #[test]
    fn links() {
        check("я [б **в**](u \"t\") c", "я б в c", &[(LINK, "б **в**"), (BOLD, "**в**")]);
        check("[a](<u v>) [b](u_(c)) [d\\]](u)", "a b d\\]", &[(LINK, "a"), (LINK, "b"), (LINK, "d\\]")]);
        check(
            "<http://a.b> <c@example.com>",
            "http://a.b c@example.com",
            &[(LINK, "http://a.b"), (LINK, "c@example.com")],
        );
        stays(
            "http://a.b/c_d, www.d.e f@example.com",
            &[(LINK, "http://a.b/c_d"), (LINK, "www.d.e"), (LINK, "f@example.com")],
        );
        check("[a][r] [r][] [r]\n\n[r]: u", "a r r\n\n[r]: u", &[(LINK, "a"), (LINK, "r"), (LINK, "r")]);
        // Every line is hidden by itself, and the marks of the quote once.
        check("> [a\n> b](u\n>   \"t\") c", "a\nb\n   c", &[(QUOTE, "> [a\n> b](u\n>   \"t\") c"), (LINK, "a\n> b")]);
        check("> [a\n> ](u)", "a\n", &[(QUOTE, "> [a\n> ](u)"), (LINK, "a\n")]);
        // Without a text nothing would be left to see.
        stays("[](u) [a] [b][c] [d](e f)", &[]);
        stays("[ ](u) [  ](u \"t\") [\n](u)\n- [ ](u)", &[]);
    }

    #[test]
    fn rules() {
        check("a\n\n---\n  * * *  \n- ___", "a\n\n―\n  ―  \n- ―", &[]);
        check("> ***", "―", &[(QUOTE, "> ***")]);
    }

    #[test]
    fn images() {
        check("![я **б**](кот.png \"t\")", "{кот.png}", &[]);
        check("a\n  ![b](u)  \n![r]\nc\n\n[r]: v", "a\n  {u}  \n{v}\nc\n\n[r]: v", &[]);
        check("> ![](u)", "{u}", &[(QUOTE, "> ![](u)")]);
        check("- a\n\n  ![b](u)", "- a\n\n  {u}", &[]);
        let image = looks("![я **б**](u \"t\")").remove(0).what;
        let (url, title, alt) = ("u".into(), "t".into(), "я б".into());
        assert_eq!(image, What::Widget(Widget::Image { url, title, alt }));
        // Not alone in the line.
        stays("a ![**b**](u)\n![b](u) ![c](u)\n\n- ![d](u)\n\n![e\nf](u)", &[]);
        check("[![a](u)](v)", "![a](u)", &[(LINK, "![a](u)")]);
    }

    /// FR-W5: what is not recognized stays as it is.
    #[test]
    fn source_stays() {
        stays("---\na: **b**\n# c\n---\n\nd", &[]);
        stays("<div>\n**a** `b`\n> c\n</div>", &[]);
        stays("a <b title=\"*c*\">d</b> <!-- **e** -->", &[]);
        stays("[a]: http://b.c \"**d**\"\n[e]:\n  <f>", &[]);
        stays("**a\n\nb** *c\n\n`d\n\n~~e\n\n[f](g\n\n![h", &[]);
        stays("```\n**a**\n# b", &[]);
        stays("- ```\n  a\n\nb", &[]);
        stays("```\na\n    ```", &[]);
        stays("a\\*b\\* &amp; c  \nd\\\ne", &[]);
        // An extra cell: not a grid.
        stays("|**a**|`b`|\n|-|-|\n|[c](d)|2|3\\|", &[]);
        stays("- |**a**|\n  |-|", &[]);
        // The quote is recognized, its text is not.
        check("> <div>\n> > *a*", "<div>\n> *a*", &[(QUOTE, "> <div>\n> > *a*")]);
        check("> ```\n> a", "```\na", &[(QUOTE, "> ```\n> a")]);
    }

    /// FR-T2: a grid in place of a table, and the look of the text in its cells.
    #[test]
    fn tables() {
        check(
            "я\n\n|**a**|`b\\|c` \\\\\\| **d**|\n|-|:-:|\n|[e](f\\|g)|![h](i) ~~j~~|\n\n**k**",
            "я\n\n|a|b|c \\\\| d|\n|-|:-:|\n|e|![h](i) j|\n\nk",
            &[(BOLD, "**a**"), (CODE, "`b\\|c`"), (BOLD, "**d**"), (LINK, "e"), (STRIKE, "~~j~~"), (BOLD, "**k**")],
        );
        let text = "😀\n\n| а | б |\n|:--|--:|\n| 1 |\n\nв";
        let all = looks(text);
        let [Decoration { range, what: What::Widget(Widget::Table(t)), reveal: None, wide: true }] = &all[..] else {
            panic!("{all:?}")
        };
        assert_eq!(units(text, *range), "| а | б |\n|:--|--:|\n| 1 |");
        assert_eq!(t.aligns, [ZN_TABLE_ALIGN_LEFT, ZN_TABLE_ALIGN_RIGHT]);
        let cells: Vec<_> = t.cells.iter().map(|c| (units(text, c.place), units(text, c.range))).collect();
        let want = [(" а ", "а"), (" б ", "б"), (" 1 ", "1"), ("", "")];
        assert_eq!(cells, want.map(|(a, b)| (a.to_string(), b.to_string())));
        assert_eq!(t.cells[3].missing, Some([" ".into(), " |".into()]));
        // znotes shows nothing in place of such lines.
        let long = |n: usize| looks(&format!("|{}|\n|-|", "a".repeat(n - 2))).len();
        assert_eq!((long(10_000), long(10_001)), (1, 0));
    }

    /// Short rows of wide tables, many in a document.
    #[test]
    fn missing_cells_share_their_text() {
        let table = format!("{}\n{}\na\n\n", "a|".repeat(1000), "-|".repeat(1000));
        let all = decorations(&table.repeat(72));
        let tables = all.iter().filter_map(|d| match &d.what {
            What::Widget(Widget::Table(t)) => Some(t),
            _ => None,
        });
        let missing: Vec<_> = tables.flat_map(|t| &t.cells).filter_map(|c| c.missing.as_ref()).collect();
        assert_eq!(missing.len(), 72 * 999);
        assert!(missing.iter().all(|m| m.iter().all(|t| matches!(t, std::borrow::Cow::Borrowed(_)))));
    }

    /// The cells of every grid.
    fn grids(text: &str) -> Vec<usize> {
        let all = decorations(text).into_iter();
        let cells = all.filter_map(|d| match d.what {
            What::Widget(Widget::Table(t)) => Some(t.cells.len()),
            _ => None,
        });
        cells.collect()
    }

    /// A table of so many columns and rows with the header, and an empty line.
    fn full(columns: usize, rows: usize) -> String {
        format!(
            "{}\n{}\n{}\n",
            "a|".repeat(columns),
            "-|".repeat(columns),
            ("b|".repeat(columns) + "\n").repeat(rows - 1)
        )
    }

    #[test]
    fn cells_in_all_grids() {
        const MOST: usize = table::MOST_CELLS_IN_ALL;
        // Short rows.
        let short = format!("{}\n{}\n{}\n", "a|".repeat(31), "-|".repeat(31), "a\n".repeat(63));
        let all = grids(&short.repeat(1_900_000 / short.len()));
        assert_eq!(all, vec![31 * 64; MOST / (31 * 64)]);
        // Exactly the limit, and one cell more.
        let most = full(20, 100).repeat(MOST / 2_000);
        assert_eq!(grids(&most).iter().sum::<usize>(), MOST);
        assert_eq!(grids(&format!("{most}{}", full(1, 1))).len(), MOST / 2_000);
        // The first one that does not fit closes the list, also for those that would fit.
        let almost = full(20, 100).repeat(MOST / 2_000 - 1) + &full(20, 99);
        assert_eq!(grids(&format!("{almost}{}", full(1, 20))).iter().sum::<usize>(), MOST);
        assert_eq!(grids(&format!("{almost}{}{}", full(1, 21), full(1, 1))).iter().sum::<usize>(), MOST - 20);
    }

    /// They are shown as the source anyway.
    #[test]
    fn tables_that_do_not_count() {
        let most = table::MOST_CELLS_IN_ALL;
        let inside = |first: &str, next: &str| {
            let table = full(20, 100);
            format!("{first}{}\n\n", table.trim_end().replace('\n', &format!("\n{next}")))
        };
        let extra = full(20, 100).trim_end().to_string() + "b|\n\n";
        let long = full(20, 99).trim_end().to_string() + "\n" + &"b".repeat(10_001) + "\n\n";
        for (table, cells) in [
            (full(20, 101), 2_020),
            (inside("- ", "  "), 2_000),
            (inside("> ", "> "), 2_000),
            (extra, 2_000),
            (long, 2_000),
        ] {
            // Text between them: otherwise the lists and the quotes would be one block.
            let text = format!("{table}text\n\n").repeat(most / cells + 1);
            assert_eq!(grids(&format!("{text}{}", full(2, 2))), [4], "{:?}", &table[..50]);
        }
    }

    /// Only blocks of the document itself: the others keep the indent of the list or the quote.
    #[test]
    fn wide_blocks() {
        let blocks = "```\na\n```\n\n|a|\n|-|\n\n![a](b)\n\n    code\n";
        let wide = |text: &str| {
            let blocks = decorations(text).into_iter();
            let blocks = blocks.filter(|d| matches!(d.what, What::Block(Block::Code) | What::Widget(_)));
            blocks.map(|d| d.wide).collect::<Vec<_>>()
        };
        assert_eq!(wide(blocks), [true; 4]);
        assert_eq!(wide(&format!("text\n\n{}", blocks.replace('\n', "\r\n"))), [true; 4]);
        let inside =
            |first: &str, mark: &str| format!("{first}{}", blocks.trim_end().replace('\n', &format!("\n{mark}")));
        for text in [inside("> ", "> "), inside("- ", "  ")] {
            let all = wide(&text);
            assert!(all.len() >= 3 && all.iter().all(|w| !w), "{text:?}: {all:?}");
        }
        assert!(decorations("# a **b** `c`\n\n> d\n\n- [ ] e\n\n---").iter().all(|d| !d.wide));
    }

    /// A block inside a block, with Cyrillic and emoji before every mark.
    #[test]
    fn positions_in_cyrillic_and_emoji() {
        check(
            "😀 **👋🏽 мир**\n\n> 😀 я\n> 😀 [ж 😀](u) `ё`\n\n- 😀 *э*\n\n  😀\n  ---",
            "😀 👋🏽 мир\n\n😀 я\n😀 ж 😀 ё\n\n- 😀 э\n\n  😀\n  ",
            &[
                (BOLD, "**👋🏽 мир**"),
                (QUOTE, "> 😀 я\n> 😀 [ж 😀](u) `ё`"),
                (LINK, "ж 😀"),
                (CODE, "`ё`"),
                (ITALIC, "*э*"),
                (heading(2), "😀\n  ---"),
            ],
        );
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

    /// Without spaces, and without backslashes: the parser takes some of them away.
    fn dense(text: &str) -> String {
        text.chars().filter(|c| !c.is_whitespace() && *c != '\\').collect()
    }

    /// What the parser reads in a paragraph or a heading. Images: their source.
    fn read<'a>(node: &'a AstNode<'a>, source: impl Fn(&'a AstNode<'a>) -> String) -> String {
        let mut out = String::new();
        let mut edges = node.traverse();
        while let Some(edge) = edges.next() {
            let NodeEdge::Start(n) = edge else { continue };
            match &n.data.borrow().value {
                NodeValue::Text(t) => out += t,
                NodeValue::Code(c) => out += &c.literal,
                NodeValue::HtmlInline(h) => out += h,
                NodeValue::FootnoteReference(_) => out += source(n).trim_start_matches("[^").trim_end_matches(']'),
                NodeValue::Image(_) => {
                    out += &source(n);
                    edges.by_ref().find(|e| matches!(e, NodeEdge::End(e) if e.same_node(n)));
                }
                // Not hidden without a text.
                NodeValue::Link(_) if blank(n) => out += &source(n),
                _ => {}
            }
        }
        dense(&out)
    }

    #[test]
    fn emoji_by_name() {
        check(":tent::cat: a:b:c :nope: `:cat:`", "⛺🐱 a:b:c :nope: :cat:", &[(CODE, "`:cat:`")]);
        check("# :tent: Поход", "⛺ Поход", &[(heading(1), "# :tent: Поход")]);
        check("[:joy:!](u)\n\n> (:cat:)", "😂!\n\n(🐱)", &[(LINK, ":joy:!"), (QUOTE, "> (:cat:)")]);
        check("|:tent:|\n|-|", "|⛺|\n|-|", &[]);
        // The source is shown in the line of the cursor.
        let all = decorations("a :cat:");
        let cat = all.iter().find(|d| d.what == What::Widget(Widget::Emoji("🐱".into()))).unwrap();
        assert_eq!((cat.range, cat.reveal), (Range16::new(2, 5), None));
        let image = decorations("![a :cat:](u)");
        assert!(image.iter().any(|d| matches!(&d.what, What::Widget(Widget::Image { alt, .. }) if alt == "a 🐱")));
    }

    /// Any text, mostly broken Markdown. What is hidden lies inside the document and does not overlap, and what is left
    /// is exactly what the parser reads as text: not a character more is hidden and not a mark less.
    #[test]
    fn random_texts() {
        const PIECES: [&str; 69] = [
            "-\n  [ ] ",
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
            "```",
            "~~~",
            "==",
            "==",
            "^",
            "^",
            "~",
            "2",
            ": ",
            "\n: ",
            "~ ",
            "- ",
            "1. ",
            "- [ ] ",
            "[x] ",
            "> ",
            "> ",
            ">",
            "# ",
            "## ",
            " #",
            "===",
            "---",
            "[",
            "](u)",
            "](u\n\"t\")",
            "![",
            "[r]",
            "\n\n[r]: u\n",
            "|",
            "\n|-|\n",
            "    ",
            "\t",
            "\\",
            "<b>",
            "http://a.b",
            "[^1]",
            "[^1]",
            "[^я]",
            "\n\n[^1]: ",
            " {#a}",
        ];
        let mut random = random();
        let (mut hidden, mut in_tables) = (0, 0);
        for _ in 0..20_000 {
            let text: String = (0..random(16) + 1).map(|_| PIECES[random(PIECES.len())]).collect();
            let map = SourceMap::new(&text);
            // Every byte that is replaced.
            let mut gone = vec![false; text.len()];
            let mut marks: Vec<Bytes> = Vec::new();
            let all = decorations(&text);
            let tables: Vec<Range16> = all.iter().filter(|d| is_table(d)).map(|d| d.range).collect();
            for d in all {
                assert!(!d.range.is_empty() && d.range.end() <= map.index.len_utf16(), "{text:?} {d:?}");
                assert!(
                    d.reveal.is_none_or(|r| r.start <= d.range.start && d.range.end() <= r.end()),
                    "{text:?} {d:?}"
                );
                if !replaces(&d) {
                    assert_eq!(d.reveal, None, "{text:?} {d:?}");
                    continue;
                }
                hidden += 1;
                let r = map.index.to_utf8(d.range.start)..map.index.to_utf8(d.range.end());
                in_tables += usize::from(tables.iter().any(|t| t.start <= d.range.start && d.range.end() <= t.end()));
                assert!(!text[r.clone()].contains(['\r', '\n']), "{text:?} {d:?}");
                assert!(gone[r.clone()].iter().all(|g| !g), "{text:?} {d:?}");
                if is_hanging(&d) {
                    let mark = text[r.clone()].trim().trim_start_matches(|c: char| c.is_ascii_digit());
                    assert!(matches!(mark, "" | "-" | "*" | "+" | "." | ")" | ":"), "{text:?} {d:?}");
                    marks.push(r.clone());
                }
                // Images are read as their source.
                gone[r].fill(!matches!(d.what, What::Widget(Widget::Image { .. })));
            }
            let arena = Arena::new();
            let root = parse(&arena, &text);
            let mut rest = gone.clone();
            for n in root.descendants() {
                let data = n.data.borrow();
                let r = map.bytes(data.sourcepos);
                let left = |r: Bytes| {
                    let left = text[r.clone()].char_indices().filter(|c| !gone[r.start + c.0]);
                    dense(&left.map(|c| c.1).collect::<String>())
                };
                let source = |n: &'_ AstNode<'_>| left(map.bytes(n.data.borrow().sourcepos));
                let want = match &data.value {
                    NodeValue::Paragraph => read(n, source),
                    // An empty one keeps its marks.
                    NodeValue::Heading(_) if n.first_child().is_some() => read(n, source),
                    NodeValue::Heading(_) => dense(&text[r.clone()]),
                    NodeValue::HtmlBlock(h) => dense(&h.literal),
                    NodeValue::FrontMatter(_) => dense(&text[r.clone()]),
                    NodeValue::CodeBlock(c) if c.closed => dense(&c.literal),
                    NodeValue::CodeBlock(c) => {
                        dense(&(char::from(c.fence_char).to_string().repeat(c.fence_length) + &c.info + &c.literal))
                    }
                    NodeValue::Table(_) => left(r.clone()),
                    NodeValue::ThematicBreak(_) => String::new(),
                    // Its first line: the title, or nothing.
                    NodeValue::Alert(_) => {
                        let line = text[r.clone()].find(['\r', '\n']).map_or(r.end, |n| r.start + n);
                        let title = text[r.start..line].split_once(']').unwrap().1;
                        assert_eq!(left(r.start..line), dense(title), "{text:?}");
                        rest[r.start..line].fill(false);
                        continue;
                    }
                    _ => continue,
                };
                assert_eq!(left(r.clone()), want, "{text:?} {:?}", data.value);
                rest[r].fill(false);
            }
            // The name of a footnote stands before its first block.
            for n in root.descendants() {
                let r = map.bytes(n.data.borrow().sourcepos);
                if let (NodeValue::FootnoteDefinition(_), Some(n)) =
                    (&n.data.borrow().value, note_label(&text[r.start..]))
                {
                    let hidden = |at: usize| gone[at];
                    assert!(
                        (r.start..r.start + 2).all(hidden) && (r.start + n - 2..r.start + n).all(hidden),
                        "{text:?}"
                    );
                    assert!(!(r.start + 2..r.start + n - 2).any(hidden), "{text:?}");
                    rest[r.start..r.start + n].fill(false);
                }
            }
            // Outside of them only marks of quotes and lists and check boxes are hidden.
            marks.into_iter().for_each(|m| rest[m].fill(false));
            let other: String = text.char_indices().filter(|c| rest[c.0]).map(|c| c.1).collect();
            let other = ["[ ]", "[x]"].iter().fold(other, |s, b| s.replace(b, ""));
            assert!(other.chars().all(|c| matches!(c, '>' | ' ' | '\t')), "{text:?} {other:?}");
        }
        assert!(hidden > 5_000);
        assert!(in_tables > 20, "{in_tables}");
    }

    /// The number of nested quotes a file of 50 KB can have. The main thread has less stack than a worker.
    #[test]
    fn deep_nesting_does_not_use_the_stack() {
        let deep = |text: String, left: &'static str| {
            let run = move || assert_eq!(seen(&text), left.repeat(text.lines().count()));
            std::thread::Builder::new().stack_size(512 * 1024).spawn(run).unwrap().join().unwrap();
        };
        deep(">".repeat(50_000) + " x", "x");
        deep((">".repeat(2_000) + "\n").repeat(100), "\n");
    }

    #[test]
    fn links_by_a_place_in_them() {
        let text = "я [**b** `c`](d \"t\")[e](f)\n\n[g][h] <http://i> www.j.k ![l](m)\n\n|[n](o)|\n|-|\n\n`[p](q)`\n\n[h]: r\n";
        let at = |part: &str, shift: usize| {
            let byte = text.find(part).unwrap() + shift;
            link_at(text, text[..byte].encode_utf16().count() as u32)
        };
        for (part, shift, want) in [
            ("[**", 0, "d"),
            ("c`", 1, "d"),
            ("[e]", 0, "f"),
            ("(f)", 3, "f"),
            ("[g]", 1, "r"),
            ("<h", 3, "http://i"),
            ("www", 2, "http://www.j.k"),
            ("[n]", 2, "o"),
        ] {
            assert_eq!(at(part, shift).as_deref(), Some(want), "{part}");
        }
        for (part, shift) in [("я", 0), ("[l]", 1), ("[p]", 1), ("r\n", 0)] {
            assert_eq!(at(part, shift), None, "{part}");
        }
    }

    /// How long a document of 5 000 lines takes: `cargo test --release --locked decorate -- --ignored --nocapture`.
    #[test]
    #[ignore]
    fn time_of_5000_lines() {
        let part = "## Раздел **один**\n\nТекст с **жирным**, *курсивом*, `кодом` и [ссылкой](http://a.b/c).\n\
                    Вторая строка ~~абзаца~~ 😀.\n\n- [ ] пункт\n- [x] ещё **один**\n  - вложенный\n\n> цитата\n> > в цитате\n\n\
                    ```rust\nfn main() {}\n```\n\n![кот](кот.png)\n\n---\n\n";
        let lines = part.lines().count();
        let text = part.repeat(5_000 / lines);
        let mut times: Vec<_> = (0..101)
            .map(|_| {
                let start = std::time::Instant::now();
                let count = std::hint::black_box(decorations(&text)).len();
                (start.elapsed(), count)
            })
            .collect();
        times.sort_unstable();
        println!("{} lines, {} bytes, {} decorations", 5_000 / lines * lines, text.len(), times[50].1);
        println!("median {:?}, the longest {:?}", times[50].0, times[100].0);
    }

    /// A whole closed block of the document is a widget, before everything that is hidden in it.
    #[test]
    fn diagrams() {
        for eol in EOLS {
            let block = "```mermaid\ngraph TD\n  A-->B\n```".replace('\n', eol);
            let text = format!("a{eol}{eol}{block}{eol}b");
            let all = looks(&text);
            let widget = &all[0];
            assert_eq!(units(&text, widget.range), block, "{eol:?}");
            assert_eq!((widget.reveal, widget.wide), (Some(widget.range), true));
            let What::Widget(Widget::Diagram { language, text }) = &widget.what else { panic!("{all:?}") };
            assert_eq!((*language, &**text), (Language::Mermaid, "graph TD\n  A-->B\n"), "one kind of line break");
            // For the source, as in any other block of code.
            assert_eq!(all.iter().filter(|d| d.what == What::Hide).count(), 2);
            assert!(all.iter().any(|d| d.what == CODE_BLOCK));
        }
        let is_drawn =
            |text: &str| decorations(text).iter().any(|d| matches!(d.what, What::Widget(Widget::Diagram { .. })));
        assert!(is_drawn("  ~~~~ puml x\na\n~~~~") && is_drawn("```PlantUML\na\n```"));
        assert!(is_drawn("```c4plantuml\na\n```") && is_drawn("~~~ UML\na\n~~~") && is_drawn("::: mermaid\na\n:::"));
        let long = |n: usize| format!("```mermaid\n{}\n```", "я".repeat(n));
        assert!(is_drawn(&long(10_000)) && !is_drawn(&long(10_001)), "znotes has no decorations in such a line");
        for code in [
            "```mermaid\na",
            "```mermaid\n \n```",
            "```js\na\n```",
            "::: mermaid\na",
            "> ```mermaid\n> a",
            "- ```mermaid\n  a",
            "[^1]\n\n[^1]: x\n\n    ```mermaid\n    a\n    ```",
            "[^1]\n\n[^1]: - ```mermaid\n      a\n      ```",
            "a\n\n: ```mermaid\n  a\n  ```",
        ] {
            assert!(!is_drawn(code), "{code:?}");
        }
    }

    /// The widget starts after the marks of its first line, and any of its lines opens the source.
    #[test]
    fn diagrams_in_lists_and_quotes() {
        for (text, start) in [
            ("> ```mermaid\n> a\n>  b\n> ```", 2),
            ("> ::: mermaid\n> a\n>  b\n> :::", 2),
            ("> x\n>\n> ```mermaid\n> a\n>  b\n> ```\n> y", 2),
            ("> > ```mermaid\n> > a\n> >  b\n> > ```", 4),
            ("> [!NOTE]\n> ```mermaid\n> a\n>  b\n> ```", 2),
            ("- ```mermaid\n  a\n   b\n  ```", 2),
            ("10. x\n\n    ```mermaid\n    a\n     b\n    ```\n11. y", 4),
            ("- [ ] x\n\n  ```mermaid\n  a\n   b\n  ```", 2),
            ("- x\n  - y\n    ```mermaid\n    a\n     b\n    ```", 4),
            ("> - ```mermaid\n>   a\n>    b\n>   ```", 4),
            ("- x\n  > ```mermaid\n  > a\n  >  b\n  > ```", 4),
        ] {
            for eol in EOLS {
                let text = text.replace('\n', eol);
                let all = looks(&text);
                let found: Vec<_> =
                    all.iter().filter(|d| matches!(d.what, What::Widget(Widget::Diagram { .. }))).collect();
                let [d] = found[..] else { panic!("{text:?}: {found:?}") };
                let What::Widget(Widget::Diagram { text: code, .. }) = &d.what else { unreachable!() };
                assert_eq!((&**code, d.wide), ("a\n b\n", false), "{text:?}");
                let lines = d.reveal.unwrap();
                assert_eq!((d.range.start - lines.start, d.range.end()), (start, lines.end()), "{text:?}");
                let before = units(&text, Range16::new(0, lines.start));
                assert!(before.is_empty() || before.ends_with(eol), "{text:?}");
                let shown = units(&text, d.range);
                assert!(shown.starts_with(['`', ':']) && shown.ends_with(['`', ':']), "{shown:?}");
            }
        }
    }
}
