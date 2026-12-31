//! The document as a list of page sections with their HTML.
//!
//! A section is a top-level block, or several of them when a raw HTML tag opened in one block is closed in another
//! (`<details>` with blank lines inside). A long top-level list is several sections: the page gets it in portions. Line
//! numbers in a section (`data-l`) count from its first line, so a new line at the top of the document does not change the
//! sections below. A block of several lines says how many (`data-n`): blank lines after it take no place on the page. The
//! HTML may contain anything the author wrote: `page.js` lets only known tags and attributes through.

use crate::alert::Alert;
use crate::diagram;
use crate::diagram_wire::Language;
use crate::dsl_blocks::Fences;
use crate::nesting;
use crate::parse::{line_starts, note_address, note_back_address, note_key, parse};
use comrak::nodes::{LineColumn, ListType, Node, NodeCodeBlock, NodeValue, TableAlignment};
use comrak::Arena;
use std::borrow::Cow;
use std::cell::OnceCell;
use std::collections::HashMap;
use std::fmt::Write;
use std::hash::{Hash, Hasher};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Section {
    pub html: String,
    pub hash: u64,
    /// First source line, from 0.
    pub line: u32,
    /// Source lines from the first block to the end of the last one.
    pub lines: u32,
}

#[cfg(test)]
pub fn render(text: &str) -> Vec<Section> {
    render_with(text, &mut Fences::new())
}

/// `fences`: which of the blocks `dsl` are diagrams.
pub fn render_with(text: &str, fences: &mut Fences) -> Vec<Section> {
    let arena = Arena::new();
    let root = parse(&arena, text);
    fences.settle(root, text);
    let mut numbers = HashMap::new();
    if text.contains("[^") {
        for n in root.descendants() {
            if let NodeValue::FootnoteReference(f) = &n.data.borrow().value {
                // 0: in a definition whose name is taken already. The parser does not go there.
                if f.ix > 0 {
                    numbers.insert(note_key(&f.name), f.ix);
                }
            }
        }
    }
    let source = Source { text, lines: OnceCell::new(), numbers };
    let blocks: Vec<Node> = root.children().collect();
    let mut out = Vec::with_capacity(blocks.len());
    let mut i = 0;
    for end in section_ends(&blocks) {
        match &blocks[i..end] {
            [list] if is_list(&list.data.borrow().value) => {
                let items: Vec<Node> = list.children().collect();
                let kind = &list.data.borrow().value;
                for (n, piece) in items.chunks(LIST_PIECE).enumerate() {
                    let line = line_of(piece[0]);
                    let mut html = String::new();
                    open_piece(kind, n * LIST_PIECE, items.len(), &mut html);
                    for item in piece {
                        block(item, 1, line, &source, &mut html);
                    }
                    close_piece(kind, &mut html);
                    out.push(section(html, line, piece[piece.len() - 1]));
                }
            }
            blocks => {
                let line = line_of(blocks[0]);
                let mut html = String::new();
                for b in blocks {
                    block(b, 0, line, &source, &mut html);
                }
                out.push(section(html, line, blocks[blocks.len() - 1]));
            }
        }
        i = end;
    }
    out
}

/// The file of a diagram: all of it is one picture, and none of the rules of Markdown apply to it.
pub fn render_file(text: &str, language: Language) -> Vec<Section> {
    let text = file_text(text);
    if text.trim().is_empty() {
        return Vec::new();
    }
    let lines = text.lines().count().max(1) as u32;
    let mut html = format!("<zn-diagram lang=\"{}\"", language.name());
    place((0, lines as usize), &mut html);
    html.push('>');
    escape(&text, &mut html);
    html.push_str("</zn-diagram>\n");
    let mut h = std::hash::DefaultHasher::new();
    (&html, lines).hash(&mut h);
    vec![Section { hash: h.finish(), html, line: 0, lines }]
}

/// What is drawn of the file of a diagram.
pub fn file_text(text: &str) -> String {
    text.strip_prefix('\u{feff}').unwrap_or(text).replace("\r\n", "\n").replace('\r', "\n")
}

/// `line`: the first one of the section; `last`: its last block.
fn section(html: String, line: usize, last: Node) -> Section {
    let html = nesting::limit(html, nesting::DEEPEST);
    let lines = last.data.borrow().sourcepos.end.line.saturating_sub(line).max(1) as u32;
    let mut h = std::hash::DefaultHasher::new();
    (&html, lines).hash(&mut h);
    Section { hash: h.finish(), html, line: line as u32, lines }
}

struct Source<'a> {
    text: &'a str,
    /// Where every line starts. Only for documents with check boxes.
    lines: OnceCell<Vec<usize>>,
    /// Numbers of footnotes by their `note_key`: only references have them.
    numbers: HashMap<String, u32>,
}

impl Source<'_> {
    /// UTF-16 units in a line before a column of the parser: 1-based, in bytes.
    fn units_before(&self, at: LineColumn) -> usize {
        let lines = self.lines.get_or_init(|| line_starts(self.text));
        let start = lines.get(at.line.saturating_sub(1)).copied().unwrap_or_default();
        self.text.get(start..start + at.column.saturating_sub(1)).map_or(0, |s| s.encode_utf16().count())
    }
}

fn line_of(n: Node) -> usize {
    n.data.borrow().sourcepos.start.line.saturating_sub(1)
}

fn lines_of(n: Node) -> usize {
    let p = n.data.borrow().sourcepos;
    (p.end.line + 1).saturating_sub(p.start.line).max(1)
}

/// Lines of an item itself, without what is nested in it.
fn item_lines(item: Node) -> usize {
    item.first_child().filter(|c| matches!(c.data.borrow().value, NodeValue::Paragraph)).map_or(1, lines_of)
}

// ---- Sections ----------------------------------------------------------------------------------------------

/// Tags without a closing one, and tags whose content is dropped anyway.
const NOT_PAIRED: [&str; 22] = [
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
    "script", "style", "iframe", "svg", "math", "object", "template", "title",
];

/// For every section the index after its last block.
fn section_ends(blocks: &[Node]) -> Vec<usize> {
    // Last block each block must stay together with.
    let mut joined: Vec<usize> = (0..blocks.len()).collect();
    let mut open: Vec<(String, usize)> = Vec::new();
    let mut count: HashMap<String, usize> = HashMap::new();
    for (i, b) in blocks.iter().enumerate() {
        let data = b.data.borrow();
        let NodeValue::HtmlBlock(h) = &data.value else { continue };
        for (name, closing) in tags(&h.literal) {
            if NOT_PAIRED.contains(&name.as_str()) {
                continue;
            }
            if !closing {
                *count.entry(name.clone()).or_default() += 1;
                open.push((name, i));
            } else if count.get(&name).is_some_and(|c| *c > 0) {
                // Tags left open inside are closed together with this one, as a browser does.
                while let Some((n, start)) = open.pop() {
                    *count.get_mut(&n).expect("counted when opened") -= 1;
                    if n == name {
                        joined[start] = joined[start].max(i);
                        break;
                    }
                }
            }
        }
    }
    let mut ends = Vec::new();
    let mut end = 0;
    for (i, j) in joined.iter().enumerate() {
        end = end.max(*j);
        if end == i {
            ends.push(i + 1);
        }
    }
    ends
}

/// Tag names of an HTML block in lower case; `true` for closing ones. Comments and attribute values are skipped.
fn tags(html: &str) -> Vec<(String, bool)> {
    let b = html.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while let Some(p) = html[i..].find('<') {
        i += p + 1;
        if html[i..].starts_with("!--") {
            match html[i..].find("-->") {
                Some(e) => i += e + 3,
                None => break,
            }
            continue;
        }
        let closing = b.get(i) == Some(&b'/');
        let start = i + closing as usize;
        let mut e = start;
        while b.get(e).is_some_and(|c| c.is_ascii_alphanumeric() || *c == b'-') {
            e += 1;
        }
        if e == start || !b[start].is_ascii_alphabetic() {
            continue;
        }
        let name = html[start..e].to_ascii_lowercase();
        let mut quote = 0;
        while let Some(&c) = b.get(e) {
            if quote != 0 {
                if c == quote {
                    quote = 0;
                }
            } else if c == b'"' || c == b'\'' {
                quote = c;
            } else if c == b'>' {
                break;
            }
            e += 1;
        }
        i = e.min(html.len());
        out.push((name, closing));
    }
    out
}

// ---- HTML --------------------------------------------------------------------------------------------------

pub fn escape(s: &str, out: &mut String) {
    let mut from = 0;
    for (i, c) in s.bytes().enumerate() {
        let e = match c {
            b'&' => "&amp;",
            b'<' => "&lt;",
            b'>' => "&gt;",
            b'"' => "&quot;",
            _ => continue,
        };
        out.push_str(&s[from..i]);
        out.push_str(e);
        from = i + 1;
    }
    out.push_str(&s[from..]);
}

/// WebKit lays out a list in quadratic time: 125 000 items would take minutes. A long one goes out in pieces. At the top
/// level every piece is a section: the page lays out all it gets in one call, and that must not take too long either.
const LIST_PIECE: usize = 500;

/// Tags of Markdown below this level are left out, their text is not. A little less than the limit for the whole section
/// (nesting.rs): the paragraph in the last of them stays, and it knows its lines.
const DEEPEST: usize = 500;

/// One block inside of `depth` others. The tree is walked without recursion: its depth is up to the author of the document.
fn block<'a>(root: Node<'a>, mut depth: usize, first_line: usize, source: &Source, out: &mut String) {
    use comrak::arena_tree::NodeEdge;
    // Inside an image only text counts: it becomes `alt`.
    let mut images = 0;
    // There are no links in links.
    let mut links = 0;
    let mut column = 0;
    // Items so far in every open list, and all of them.
    let mut items: Vec<(usize, usize)> = Vec::new();
    for edge in root.traverse() {
        let (node, enter) = match edge {
            NodeEdge::Start(n) => (n, true),
            NodeEdge::End(n) => (n, false),
        };
        let data = node.data.borrow();
        if images > 0 {
            match &data.value {
                NodeValue::Image(link) => {
                    images = if enter { images + 1 } else { images - 1 };
                    if images == 0 {
                        out.push('"');
                        attr("title", &link.title, out);
                        out.push('>');
                    }
                }
                NodeValue::Text(t) if enter => escape(t, out),
                NodeValue::Code(c) if enter => escape(&c.literal, out),
                NodeValue::ShortCode(s) if enter => out.push_str(&s.emoji),
                NodeValue::SoftBreak | NodeValue::LineBreak if enter => out.push(' '),
                _ => {}
            }
            continue;
        }
        if nests(&data.value) {
            depth = if enter { depth + 1 } else { depth - 1 };
            // On the way out the element is not counted any more.
            if depth + !enter as usize > DEEPEST {
                if let (NodeValue::Alert(a), true) = (&data.value, enter) {
                    escape(a.title.as_deref().unwrap_or_default(), out);
                    out.push('\n');
                }
                continue;
            }
        }
        let l = data.sourcepos.start.line.saturating_sub(1).saturating_sub(first_line);
        match &data.value {
            NodeValue::Paragraph if is_tight(node) => {
                // The next thing in a tight item starts on its own line.
                if !enter && node.next_sibling().is_some() {
                    out.push('\n');
                }
            }
            NodeValue::Paragraph => {
                let note = node.parent().filter(|p| is_note(p));
                if let (false, Some(note), None) = (enter, note, node.next_sibling()) {
                    note_back(note, out);
                }
                tag("p", l, lines_of(node), enter, out);
                if let (true, Some(note), None) = (enter, note, node.previous_sibling()) {
                    note_number(note, source, out);
                }
            }
            // Its number and the way back stand in its first and last paragraph, or on their own.
            NodeValue::FootnoteDefinition(_) => {
                let paragraph =
                    |n: Option<Node>| n.is_some_and(|n| matches!(n.data.borrow().value, NodeValue::Paragraph));
                let (first, last) = (node.first_child(), node.last_child());
                if enter {
                    out.push_str("<div data-note");
                    place((l, item_lines(node)), out);
                    out.push_str(">\n");
                    if !paragraph(first) {
                        out.push_str("<p>");
                        note_number(node, source, out);
                        out.push_str(if first.is_some() { "</p>\n" } else { "" });
                    }
                } else {
                    if !paragraph(last) {
                        out.push_str(if last.is_some() { "<p>" } else { "" });
                        note_back(node, out);
                        out.push_str("</p>\n");
                    }
                    out.push_str("</div>\n");
                }
            }
            NodeValue::FootnoteReference(f) if enter => {
                out.push_str("<sup>");
                if links == 0 {
                    out.push_str("<a href=\"");
                    escape(&note_address(&f.name), out);
                    out.push_str("\">");
                }
                match source.numbers.get(&note_key(&f.name)) {
                    Some(n) => _ = write!(out, "{n}"),
                    None => escape(f.name.trim(), out),
                }
                out.push_str(if links == 0 { "</a></sup>" } else { "</sup>" });
            }
            NodeValue::Heading(h) => tag(
                ["h1", "h2", "h3", "h4", "h5", "h6"][h.level.clamp(1, 6) as usize - 1],
                l,
                lines_of(node),
                enter,
                out,
            ),
            NodeValue::BlockQuote => tag("blockquote", l, 1, enter, out),
            // Without a title of its own the page puts the name of the alert there, in the language of the interface.
            NodeValue::Alert(a) if enter => {
                let _ = write!(
                    out,
                    "<blockquote data-l=\"{l}\" data-alert=\"{}\"><zn-alert>",
                    Alert::new(a.alert_type).name()
                );
                escape(a.title.as_deref().unwrap_or_default().trim(), out);
                out.push_str("</zn-alert>\n");
            }
            NodeValue::Alert(_) => out.push_str("</blockquote>\n"),
            list if is_list(list) => {
                if enter {
                    let all = node.children().count();
                    items.push((0, all));
                    open_piece(list, 0, all, out);
                } else {
                    items.pop();
                    close_piece(list, out);
                }
            }
            NodeValue::Item(_) => {
                next_piece(node, enter, &mut items, out);
                tag("li", l, item_lines(node), enter, out);
            }
            NodeValue::TaskItem(t) => {
                next_piece(node, enter, &mut items, out);
                tag("li", l, item_lines(node), enter, out);
                if enter {
                    // Line in the section, and where on that line the character between the brackets is. Before it there
                    // are only markers, but the name of a footnote may be in any language.
                    let at = t.symbol_sourcepos.start;
                    let line = at.line.saturating_sub(1).saturating_sub(first_line);
                    let done = if t.symbol.is_some() { " done" } else { "" };
                    let _ = write!(out, "<zn-check{done} at=\"{line} {}\"></zn-check> ", source.units_before(at));
                }
            }
            // It has no tag: one more definition of the same term is an item of its own.
            NodeValue::DescriptionItem(_) => next_piece(node, enter, &mut items, out),
            NodeValue::DescriptionTerm => tag("dt", l, lines_of(node), enter, out),
            NodeValue::DescriptionDetails => tag("dd", l, item_lines(node), enter, out),
            NodeValue::CodeBlock(c) if enter && diagram_language(c).is_some() => {
                let language = diagram_language(c).map_or("", |l| l.name());
                let _ = write!(out, "<zn-diagram lang=\"{language}\"");
                place((l, lines_of(node)), out);
                out.push('>');
                escape(&diagram_text(c), out);
                out.push_str("</zn-diagram>\n");
            }
            NodeValue::CodeBlock(c) if enter => {
                code(code_language(c), &c.literal, (l, lines_of(node)), out);
            }
            NodeValue::FrontMatter(s) if enter => code("yaml", s.trim_end(), (l, lines_of(node)), out),
            NodeValue::HtmlBlock(h) if enter => out.push_str(&foreign(&h.literal)),
            NodeValue::ThematicBreak(_) if enter => {
                let _ = writeln!(out, "<hr data-l=\"{l}\">");
            }
            NodeValue::Table(_) => out.push_str(if enter { "<table>\n" } else { "</tbody></table>\n" }),
            NodeValue::TableRow(r) => {
                column = 0;
                if enter && r.header {
                    out.push_str("<thead>");
                }
                tag("tr", l, 1, enter, out);
                if !enter && r.header {
                    out.push_str("</thead><tbody>\n");
                }
            }
            NodeValue::TableCell => {
                cell(node, column, enter, out);
                column += !enter as usize;
            }
            NodeValue::Text(t) if enter => escape(t, out),
            NodeValue::ShortCode(s) if enter => out.push_str(&s.emoji),
            NodeValue::Code(c) if enter => {
                out.push_str("<code>");
                escape(&c.literal, out);
                out.push_str("</code>");
            }
            NodeValue::HtmlInline(s) | NodeValue::Raw(s) if enter => out.push_str(&foreign(s)),
            NodeValue::SoftBreak if enter => out.push('\n'),
            NodeValue::LineBreak if enter => out.push_str("<br>\n"),
            NodeValue::Emph(_) => out.push_str(if enter { "<em>" } else { "</em>" }),
            NodeValue::Strong(_) => out.push_str(if enter { "<strong>" } else { "</strong>" }),
            NodeValue::Strikethrough(_) => out.push_str(if enter { "<del>" } else { "</del>" }),
            NodeValue::Highlight => out.push_str(if enter { "<mark>" } else { "</mark>" }),
            NodeValue::Superscript => out.push_str(if enter { "<sup>" } else { "</sup>" }),
            NodeValue::Subscript => out.push_str(if enter { "<sub>" } else { "</sub>" }),
            NodeValue::Link(link) => {
                links = if enter { links + 1 } else { links - 1 };
                if enter {
                    out.push_str("<a href=\"");
                    escape(&link.url, out);
                    out.push('"');
                    attr("title", &link.title, out);
                    out.push('>');
                } else {
                    out.push_str("</a>");
                }
            }
            NodeValue::Image(link) if enter => {
                images = 1;
                out.push_str("<img src=\"");
                escape(&link.url, out);
                out.push_str("\" alt=\"");
            }
            _ => {}
        }
    }
}

/// The texts of the blocks with lists of views, in their order: what the reader has chosen follows them.
pub fn view_blocks(text: &str, fences: &mut Fences) -> Vec<String> {
    // Most documents have none, and need no second look of the parser.
    let has = |name: &[u8]| text.as_bytes().windows(name.len()).any(|w| w.eq_ignore_ascii_case(name));
    if fences.known.is_empty() && !has(b"structurizr") {
        return Vec::new();
    }
    let arena = Arena::new();
    let root = parse(&arena, text);
    fences.settle(root, text);
    let blocks = root.descendants().filter_map(|node| match &node.data.borrow().value {
        NodeValue::CodeBlock(c) if diagram_language(c) == Some(Language::Structurizr) => Some(diagram_text(c)),
        _ => None,
    });
    blocks.collect()
}

/// The name of the language after the fence, as the author wrote it.
pub fn code_language(block: &NodeCodeBlock) -> &str {
    block.info.split_whitespace().next().unwrap_or("")
}

/// A block that is shown as a picture (page.js). While it is being typed, before its last line is there, and when there is
/// nothing in it, it is shown as code.
pub fn diagram_language(block: &NodeCodeBlock) -> Option<Language> {
    let name = code_language(block);
    let whole = block.fenced && block.closed && !block.literal.trim().is_empty();
    diagram::language(name).filter(|_| whole)
}

/// What is drawn, the same in all modes. The engines know one kind of line break.
pub fn diagram_text(block: &NodeCodeBlock) -> String {
    block.literal.replace("\r\n", "\n").replace('\r', "\n")
}

/// HTML of the author. Elements `zn-…` are made only here: page.js leaves out the unknown one that they become, and shows
/// what is inside.
fn foreign(html: &str) -> Cow<'_, str> {
    let own = |i: usize| html.as_bytes()[i..].get(1..4).is_some_and(|n| n.eq_ignore_ascii_case(b"zn-"));
    let mut out = Cow::Borrowed("");
    let mut from = 0;
    for (i, _) in html.match_indices('<').filter(|(i, _)| own(*i)) {
        out += &html[from..i];
        out += "<x-";
        from = i + 1;
    }
    out += &html[from..];
    out
}

/// Elements that can be inside one another without end.
fn nests(v: &NodeValue) -> bool {
    use NodeValue::*;
    is_list(v)
        || matches!(v, BlockQuote | Alert(_) | Item(_) | TaskItem(_) | DescriptionDetails | FootnoteDefinition(_))
        || matches!(v, Emph(_) | Strong(_) | Strikethrough(_) | Highlight | Superscript | Subscript)
}

fn is_note(n: &Node) -> bool {
    matches!(n.data.borrow().value, NodeValue::FootnoteDefinition(_))
}

/// The number of a footnote, or its name when no reference leads to it.
fn note_number(note: Node, source: &Source, out: &mut String) {
    let NodeValue::FootnoteDefinition(f) = &note.data.borrow().value else { return };
    out.push_str("<sup>");
    match source.numbers.get(&note_key(&f.name)).filter(|_| f.total_references > 0) {
        Some(n) => _ = write!(out, "{n}"),
        None => escape(&f.name, out),
    }
    out.push_str("</sup> ");
}

fn note_back(note: Node, out: &mut String) {
    let NodeValue::FootnoteDefinition(f) = &note.data.borrow().value else { return };
    if f.total_references > 0 {
        out.push_str(" <a href=\"");
        escape(&note_back_address(&f.name), out);
        // Not as an emoji.
        out.push_str("\" data-back>↩\u{fe0e}</a>");
    }
}

fn is_list(v: &NodeValue) -> bool {
    matches!(v, NodeValue::List(_) | NodeValue::DescriptionList)
}

/// Before an item: ends the piece of the list if it is full, and starts the next one.
fn next_piece(item: Node, enter: bool, items: &mut [(usize, usize)], out: &mut String) {
    let (true, Some((n, all)), Some(list)) = (enter, items.last_mut(), item.parent()) else { return };
    let list = &list.data.borrow().value;
    if *n > 0 && *n % LIST_PIECE == 0 {
        close_piece(list, out);
        open_piece(list, *n, *all, out);
    }
    *n += 1;
}

/// The piece of a list that starts after `before` of its `all` items. `data-more`: another piece follows.
fn open_piece(list: &NodeValue, before: usize, all: usize, out: &mut String) {
    let _ = write!(out, "<{}", list_tag(list));
    if all - before > LIST_PIECE {
        out.push_str(" data-more");
    }
    match list {
        NodeValue::List(l) if l.list_type == ListType::Ordered && l.start + before != 1 => {
            let _ = write!(out, " start=\"{}\"", l.start + before);
        }
        _ => {}
    }
    out.push_str(">\n");
}

fn close_piece(list: &NodeValue, out: &mut String) {
    let _ = writeln!(out, "</{}>", list_tag(list));
}

fn list_tag(list: &NodeValue) -> &'static str {
    match list {
        NodeValue::List(l) if l.list_type == ListType::Ordered => "ol",
        NodeValue::List(_) => "ul",
        _ => "dl",
    }
}

fn tag(name: &str, line: usize, lines: usize, enter: bool, out: &mut String) {
    if !enter {
        let _ = writeln!(out, "</{name}>");
        return;
    }
    let _ = write!(out, "<{name}");
    place((line, lines), out);
    out.push('>');
}

/// First line and number of lines.
fn place((line, lines): (usize, usize), out: &mut String) {
    let _ = write!(out, " data-l=\"{line}\"");
    if lines > 1 {
        let _ = write!(out, " data-n=\"{lines}\"");
    }
}

fn attr(name: &str, value: &str, out: &mut String) {
    if !value.is_empty() {
        let _ = write!(out, " {name}=\"");
        escape(value, out);
        out.push('"');
    }
}

fn code(language: &str, text: &str, lines: (usize, usize), out: &mut String) {
    out.push_str("<pre");
    place(lines, out);
    out.push_str("><code");
    if !language.is_empty() {
        out.push_str(" class=\"language-");
        escape(language, out);
        out.push('"');
    }
    out.push('>');
    escape(text, out);
    out.push_str("</code></pre>\n");
}

/// A paragraph of a tight list has no `<p>`, and a term never has one.
fn is_tight(paragraph: Node) -> bool {
    match paragraph.parent().map(|p| (p, p.data.borrow())) {
        Some((_, p)) if matches!(p.value, NodeValue::DescriptionTerm) => return true,
        Some((details, p)) if matches!(p.value, NodeValue::DescriptionDetails) => {
            let item = details.parent();
            return item.is_some_and(|i| matches!(&i.data.borrow().value, NodeValue::DescriptionItem(i) if i.tight));
        }
        _ => {}
    }
    let list = paragraph.parent().and_then(|item| {
        matches!(item.data.borrow().value, NodeValue::Item(_) | NodeValue::TaskItem(_)).then(|| item.parent()).flatten()
    });
    list.is_some_and(|l| matches!(&l.data.borrow().value, NodeValue::List(l) if l.tight))
}

fn cell(node: Node, column: usize, enter: bool, out: &mut String) {
    let Some(row) = node.parent() else { return };
    let name = if matches!(&row.data.borrow().value, NodeValue::TableRow(r) if r.header) { "th" } else { "td" };
    if !enter {
        let _ = write!(out, "</{name}>");
        return;
    }
    let _ = write!(out, "<{name}");
    if let Some(table) = row.parent() {
        if let NodeValue::Table(t) = &table.data.borrow().value {
            match t.alignments.get(column) {
                Some(TableAlignment::Left) => out.push_str(" align=\"left\""),
                Some(TableAlignment::Center) => out.push_str(" align=\"center\""),
                Some(TableAlignment::Right) => out.push_str(" align=\"right\""),
                _ => {}
            }
        }
    }
    out.push('>');
}

#[cfg(test)]
mod tests {
    use super::*;

    fn page(text: &str) -> String {
        render(text).into_iter().map(|s| s.html).collect()
    }

    /// AC-S1: every construct of CommonMark and GFM against the expected structure.
    #[test]
    fn reference_document() {
        let expected = include_str!("../tests/reference.html");
        let got = page(include_str!("../tests/reference.md"));
        if std::env::var_os("UPDATE_REFERENCE").is_some() {
            std::fs::write(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/reference.html"), &got).unwrap();
        } else {
            assert_eq!(got, expected);
        }
    }

    #[test]
    fn lines_count_from_the_section() {
        let below = |text| render(text).pop().unwrap();
        let (a, b) = (below("one\n\n- x\n- y\n"), below("new\n\none\n\n- x\n- y\n"));
        assert_eq!(a.html, "<ul>\n<li data-l=\"0\">x</li>\n<li data-l=\"1\">y</li>\n</ul>\n");
        assert_eq!((a.hash, a.line, b.line), (b.hash, 2, 4));
    }

    #[test]
    fn places_of_check_boxes() {
        let html = page("текст\n\n> - [ ] a\n>   1. * [x] b\n");
        assert!(html.contains("<zn-check at=\"0 5\"></zn-check> a"), "{html}");
        assert!(html.contains("<zn-check done at=\"1 10\"></zn-check> b"), "{html}");
    }

    /// Without the blank lines after a block, with the fences of the code.
    #[test]
    fn numbers_of_lines() {
        let text = "one\ntwo\n\n\n```\na\n\nb\n```\n\n- x\n  y\n\n  z\n- w\n\n<b>\n\n<div>\n\nin\n\n</div>\n";
        let s = render(text);
        assert_eq!(
            s.iter().map(|s| (s.line, s.lines)).collect::<Vec<_>>(),
            [(0, 2), (4, 5), (10, 5), (16, 1), (18, 5)]
        );
        assert!(s[0].html.starts_with("<p data-l=\"0\" data-n=\"2\">"), "{}", s[0].html);
        assert!(s[1].html.starts_with("<pre data-l=\"0\" data-n=\"5\">"), "{}", s[1].html);
        assert!(s[2].html.contains("<li data-l=\"0\" data-n=\"2\">") && s[2].html.contains("<li data-l=\"4\">"));
        // Lines after a YAML block, and with the line breaks of old files.
        for text in ["---\na: 1\n---\n\nx\n", "---\r\na: 1\r\n---\r\n\r\nx\r\n", "a\rb\r\r\rx\r"] {
            assert_eq!(render(text).last().unwrap().line, 4, "{text:?}");
        }
    }

    #[test]
    fn a_changed_definition_changes_only_its_links() {
        let hashes =
            |url| render(&format!("[a][x]\n\nplain\n\n[x]: {url}\n")).iter().map(|s| s.hash).collect::<Vec<_>>();
        let (old, new) = (hashes("/1"), hashes("/2"));
        assert_ne!(old[0], new[0]);
        assert_eq!(old[1..], new[1..]);
    }

    #[test]
    fn paired_tags_join_their_blocks() {
        let s = render("a\n\n<details><summary>s</summary>\n\nin *side*\n\n- x\n\n</details>\n\nb\n");
        assert_eq!(s.len(), 3);
        assert!(s[1].html.contains("<em>side</em>") && s[1].html.contains("</details>"));
        // Nested ones, and names in another case.
        assert_eq!(render("<div>\n\n<DETAILS>\n\nx\n\n</details>\n\ny\n\n</div>\n\nz\n").len(), 2);
    }

    #[test]
    fn unclosed_tags_stay_in_their_block() {
        assert_eq!(render("<div>\n\na\n\nb\n").len(), 3);
        assert_eq!(render("<div>\n\na\n\n</span>\n\nb\n").len(), 4);
        assert_eq!(render("<img alt=\"</div>\">\n\n<!-- <div> -->\n\n</div>\n\na\n").len(), 4);
    }

    /// The number of nested quotes a file of 50 KB can have. A thread's stack must not depend on it.
    #[test]
    fn deep_nesting_does_not_use_the_stack() {
        std::thread::Builder::new()
            .stack_size(crate::worker::STACK)
            .spawn(|| {
                let html = page(&(">".repeat(50_000) + " x"));
                assert_eq!(html.matches("<blockquote").count(), DEEPEST);
                assert_eq!(html.matches("</blockquote").count(), DEEPEST);
                assert!(html.contains("<p data-l=\"0\">x</p>"));
            })
            .unwrap()
            .join()
            .unwrap();
    }

    /// Quotes in lists (the parser itself stops lists at 100 levels) and what comes after them.
    #[test]
    fn tags_below_the_limit_are_left_out_in_pairs() {
        let html = page(&("- ".repeat(40) + &">".repeat(600) + " *deep*\n\nafter\n\n- *x*\n"));
        for (name, count) in [("ul", 41), ("li", 41), ("blockquote", DEEPEST - 80), ("em", 1)] {
            assert_eq!(html.matches(&format!("<{name}")).count(), count, "{name}");
            assert_eq!(html.matches(&format!("</{name}>")).count(), count, "{name}");
        }
        assert!(html.contains("<p data-l=\"0\">deep</p>"));
        assert!(html.ends_with("<p data-l=\"0\">after</p>\n<ul>\n<li data-l=\"0\"><em>x</em></li>\n</ul>\n"));
    }

    /// Tags the author wrote, in a block and in a line, also closed in another block, and together with Markdown.
    #[test]
    fn deep_raw_html_is_limited() {
        let many = 50_000;
        let (open, close) = ("<div>".repeat(many), "</div>".repeat(many));
        for text in [
            format!("{open}bottom{close}\n\nafter\n"),
            format!("{open}\n\nbottom\n\n{close}\n\nafter\n"),
            format!("a {open}bottom\n\nafter\n"),
            format!("{} {open}bottom\n\nafter\n", ">".repeat(300)),
        ] {
            let html = page(&text);
            let tags = html.matches("<div>").count() + html.matches("<blockquote").count();
            assert!((nesting::DEEPEST - 1..=nesting::DEEPEST).contains(&tags), "{tags}: {}", &text[..20]);
            assert!(html.contains("bottom") && html.ends_with("<p data-l=\"0\">after</p>\n"));
        }
    }

    #[test]
    fn many_open_and_close_tags_are_linear() {
        let text = "<div>\n\n</p>\n\n".repeat(20_000);
        let took = crate::clock::took(|| assert_eq!(render(&text).len(), 40_000));
        assert!(took.as_secs() < 5, "{took:?}");
    }

    #[test]
    fn long_lists_go_in_pieces() {
        let html = page(&"7. a\n   - b\n".repeat(1200));
        assert_eq!(html.matches("<ol").count(), 3);
        assert!(html.contains("<ol data-more start=\"507\">\n<li data-l=\"0\">a"), "{}", &html[..200]);
        assert_eq!(html.matches("<ul>").count(), 1200);
        assert_eq!(html.matches("data-more").count(), 2, "not the last one");
        assert_eq!(page(&"- a\n".repeat(500)).matches("<ul").count(), 1);
    }

    /// Every piece is a section with its own lines, so the page gets a long list in portions. What is inside of another
    /// block stays together.
    #[test]
    fn pieces_of_a_long_list_are_sections() {
        let s = render(&("before\n\n".to_string() + &"3. [ ] a\n\n   b\n\n".repeat(1200) + "after\n"));
        let lines = [(0, 1), (2, 1999), (2002, 1999), (4002, 799), (4802, 1)];
        assert_eq!(s.iter().map(|s| (s.line, s.lines)).collect::<Vec<_>>(), lines);
        for (i, start) in
            [(1, "<ol data-more start=\"3\">"), (2, "<ol data-more start=\"503\">"), (3, "<ol start=\"1003\">")]
        {
            assert!(s[i].html.starts_with(&format!("{start}\n<li data-l=\"0\">")), "{}", &s[i].html[..100]);
            assert!(s[i].html.contains("<zn-check at=\"4 4\">") && s[i].html.ends_with("</li>\n</ol>\n"));
        }
        assert_eq!(render(&"> - a\n".repeat(1200)).len(), 1);
        // A change in one piece leaves the others as they are.
        let (old, new) = (render(&"- a\n".repeat(1200)), render(&("- b\n".to_string() + &"- a\n".repeat(1199))));
        assert_ne!(old[0].hash, new[0].hash);
        assert_eq!(old[1..], new[1..]);
    }

    #[test]
    fn blocks_with_lists_of_views() {
        let text = "```structurizr\r\na\r\n```\n- x\n\n  ```Structurizr-DSL\n  b\n  ```\n```mermaid\nc\n```\n```structurizr\nd\n";
        assert_eq!(view_blocks(text, &mut Fences::new()), ["a\n", "b\n"]);
        assert_eq!(view_blocks("```mermaid\nc\n```\n", &mut Fences::new()), [""; 0]);
    }

    #[test]
    fn diagrams() {
        let html = page("```mermaid x\ngraph TD; A-->B\n<b>&\n```\n");
        let want = "<zn-diagram lang=\"mermaid\" data-l=\"0\" data-n=\"4\">graph TD; A--&gt;B\n&lt;b&gt;&amp;\n</zn-diagram>\n";
        assert_eq!(html, want);
        // In any place, with any line breaks and after the mark some editors put at the start of a file.
        for text in [
            "> ~~~ Mermaid\n> graph TD; A-->B\n> <b>&\n> ~~~\n",
            "- x\n  ```mermaid\n  graph TD; A-->B\n  <b>&\n  ```\n",
            "::: mermaid\ngraph TD; A-->B\n<b>&\n:::\n",
            "> - ::: mermaid\n>   graph TD; A-->B\n>   <b>&\n>   :::\n",
            "```mermaid\r\ngraph TD; A-->B\r\n<b>&\n```\r\n",
            "```mermaid\rgraph TD; A-->B\r<b>&\r```\r",
            "\u{feff}```mermaid\ngraph TD; A-->B\n<b>&\n```\n",
        ] {
            let html = page(text);
            assert!(html.contains(">graph TD; A--&gt;B\n&lt;b&gt;&amp;\n</zn-diagram>"), "{text:?}: {html}");
        }
        for name in ["plantuml", "PlantUML", "puml", "c4plantuml", "UML"] {
            let html = page(&format!("```{name}\n@startuml\nA -> B\n@enduml\n```\n"));
            assert!(html.starts_with("<zn-diagram lang=\"plantuml\" data-l=\"0\" data-n=\"5\">@startuml\n"), "{html}");
        }
        // Not closed yet, empty, not fenced, in another language.
        for text in [
            "```mermaid\ngraph TD; A-->B\n",
            "```mermaid\n\n```\n",
            "    mermaid\n",
            "```mermaids\nx\n```\n",
            "> ```mermaid\n> x\n\n```\n",
        ] {
            let html = page(text);
            assert!(!html.contains("zn-diagram") && html.contains("<pre"), "{text:?}: {html}");
        }
    }

    /// Without an end it is a text, as in other programs.
    #[test]
    fn a_directive_without_an_end() {
        assert_eq!(page("::: mermaid\na\n"), "<p data-l=\"0\" data-n=\"2\">::: mermaid\na</p>\n");
        assert_eq!(page("::: note\na\n:::\n"), "<p data-l=\"0\" data-n=\"3\">::: note\na\n:::</p>\n");
    }

    /// Elements for page.js are only those made here: the author writes diagrams as blocks of code.
    #[test]
    fn elements_of_the_page_are_not_taken_from_the_author() {
        for text in [
            "<zn-diagram lang=\"mermaid\">graph TD; A-->B</zn-diagram>\n",
            "a <zn-diagram lang=\"mermaid\">graph</zn-diagram> b\n",
            "<div><ZN-Diagram lang=plantuml>A -> B</ZN-Diagram></div>\n",
            "<div>\n<b><zn-check at=\"0 1\"></zn-check><zn-diagram>x\n",
            "<!-- --><p><zn-diagram\nlang=\"mermaid\">x</zn-diagram></p>\n",
        ] {
            let html = page(text).to_lowercase();
            assert!(!html.contains("<zn-") && html.contains("<x-zn-"), "{text:?}: {html}");
        }
        assert_eq!(foreign("a <b> <zn"), "a <b> <zn");
    }

    #[test]
    fn alerts() {
        for a in crate::alert::Alert::ALL {
            let name = a.name();
            let want = format!("<blockquote data-l=\"0\" data-alert=\"{name}\"><zn-alert></zn-alert>\n<p data-l=\"1\">x</p>\n</blockquote>\n");
            assert_eq!(page(&format!("> [!{name}]\n> x\n")), want);
            assert_eq!(page(&format!("> [!{}]\r\n> x\r\n", name.to_uppercase())), want);
        }
        let empty = "<blockquote data-l=\"0\" data-alert=\"tip\"><zn-alert></zn-alert>\n</blockquote>\n";
        assert_eq!(page("> [!TIP]"), empty);
        assert_eq!(page("> [!TIP] &nbsp;"), empty);
        // The title is a text, whatever is in it.
        let html = page("> [!TIP] <img src=x> **a** &lt;b&gt; ==c==\n\n==d==\n");
        assert!(html.contains("<zn-alert>&lt;img src=x&gt; **a** &lt;b&gt; ==c==</zn-alert>"), "{html}");
        let html = page("- a\n  > [!TIP]\n  > > b\n  > - c\n\n> [!NOPE]\n> d\n");
        assert!(html.contains("data-alert=\"tip\"><zn-alert></zn-alert>\n<blockquote data-l=\"2\"><p"), "{html}");
        assert!(html.contains("<blockquote data-l=\"0\"><p data-l=\"0\" data-n=\"2\">[!NOPE]"), "{html}");
        // Only znotes makes them.
        let html = page("<zn-alert>a</zn-alert>\n\nb <ZN-alert>c\n");
        assert!(!html.to_lowercase().contains("<zn-"), "{html}");
        // Below the limit only the text is left.
        let html = page(&(">".repeat(600) + "[!TIP] deep\n"));
        assert!(html.contains("deep") && !html.contains("zn-alert"), "{html}");
        assert_eq!(html.matches("<blockquote").count(), html.matches("</blockquote>").count());
    }

    #[test]
    fn highlights() {
        assert_eq!(
            page("==a **b**== [==c==](u)\n"),
            "<p data-l=\"0\"><mark>a <strong>b</strong></mark> <a href=\"u\"><mark>c</mark></a></p>\n"
        );
        assert_eq!(page("a==b and c==d\n"), "<p data-l=\"0\">a==b and c==d</p>\n");
        let deep = page(&("==a ".repeat(2_000) + &" b==".repeat(2_000)));
        assert_eq!(deep.matches("<mark>").count(), deep.matches("</mark>").count());
        assert!((1..=DEEPEST).contains(&deep.matches("<mark>").count()));
    }

    #[test]
    fn definition_lists() {
        let tight =
            "<dl>\n<dt data-l=\"0\">a</dt>\n<dd data-l=\"1\">b</dd>\n<dd data-l=\"2\" data-n=\"2\">c\nd</dd>\n</dl>\n";
        assert_eq!(page("a\n: b\n: c\n  d\n"), tight);
        let loose = "<dl>\n<dt data-l=\"0\">a</dt>\n<dd data-l=\"2\"><p data-l=\"2\">b</p>\n<p data-l=\"4\">c</p>\n</dd>\n</dl>\n";
        assert_eq!(page("a\n\n: b\n\n  c\n"), loose);
        // In a quote and in a list item, and with other blocks inside.
        for text in ["> a\n> : b\n", "- a\n  : b\n"] {
            let html = page(text);
            assert!(html.contains("<dl>\n<dt data-l=\"0\">a</dt>\n<dd data-l=\"1\">b</dd>\n</dl>"), "{html}");
        }
        let html = page("a\n: - [ ] b\n\n  > c\n\n  ```mermaid\n  graph TD; A-->B\n  ```\n");
        assert!(html.contains("<zn-check at=\"1 5\"></zn-check>"), "{html}");
        assert!(
            html.contains("<blockquote data-l=\"3\">")
                && html.contains("<zn-diagram lang=\"mermaid\" data-l=\"5\" data-n=\"3\">"),
            "{html}"
        );
        assert_eq!(page("Дистанция\n~ 5 км\n"), "<p data-l=\"0\" data-n=\"2\">Дистанция\n~ 5 км</p>\n");
        let deep = page(&(0..700).map(|n| format!("a\n{}: ", "  ".repeat(n))).collect::<String>());
        assert_eq!(deep.matches("<dd").count(), deep.matches("</dd>").count());
    }

    /// As with other long lists: the lines of every piece count from its first one.
    #[test]
    fn pieces_of_a_long_definition_list() {
        let s = render(&("before\n\n".to_string() + &"a\n: b\n\n".repeat(1200) + "# after\n"));
        let lines = [(0, 1), (2, 1499), (1502, 1499), (3002, 599), (3602, 1)];
        assert_eq!(s.iter().map(|s| (s.line, s.lines)).collect::<Vec<_>>(), lines);
        for (i, start) in [(1, "<dl data-more>"), (2, "<dl data-more>"), (3, "<dl>")] {
            assert!(
                s[i].html.starts_with(&format!("{start}\n<dt data-l=\"0\">a</dt>\n<dd data-l=\"1\">")),
                "{}",
                &s[i].html[..100]
            );
            assert!(s[i].html.ends_with("</dd>\n</dl>\n"));
        }
        let quote = render(&"> a\n> : b\n>\n".repeat(1200));
        assert_eq!((quote.len(), quote[0].html.matches("<dl").count()), (1, 3));
    }

    #[test]
    fn footnotes() {
        let html = page("a[^имя] b[^1][^имя]\n\n[^1]: c\n\nmiddle\n\n[^имя]: d\n\n    e\n[^no]: f\n");
        let want = "<p data-l=\"0\">a<sup><a href=\"#fn:имя\">1</a></sup> b<sup><a href=\"#fn:1\">2</a></sup>\
                    <sup><a href=\"#fn:имя\">1</a></sup></p>\n\
                    <div data-note data-l=\"0\">\n<p data-l=\"0\"><sup>2</sup> c <a href=\"#fnref:1\" data-back>↩\u{fe0e}</a></p>\n</div>\n\
                    <p data-l=\"0\">middle</p>\n\
                    <div data-note data-l=\"0\">\n<p data-l=\"0\"><sup>1</sup> d</p>\n\
                    <p data-l=\"2\">e <a href=\"#fnref:имя\" data-back>↩\u{fe0e}</a></p>\n</div>\n\
                    <div data-note data-l=\"0\">\n<p data-l=\"0\"><sup>no</sup> f</p>\n</div>\n";
        assert_eq!(html, want);
        // Without a definition it is a text.
        assert_eq!(page("a[^нет]\n"), "<p data-l=\"0\">a[^нет]</p>\n");
        // Its first and last blocks are not paragraphs; nothing in it yet.
        let html = page("a[^1]\n\n[^1]:\n    ```\n    b\n    ```\n");
        assert!(
            html.contains("<p><sup>1</sup> </p>\n<pre") && html.contains("</pre>\n<p> <a href=\"#fnref:1\""),
            "{html}"
        );
        let html = page("a[^1]\n\n[^1]:\n");
        assert!(html.contains("<p><sup>1</sup>  <a href=\"#fnref:1\" data-back>"), "{html}");
        // In a cell, in another footnote, in a link and in the description of an image.
        let html = page("|a[^1]|\n|-|\n\n[^1]: b[^2]\n[^2]: [c[^1]](u) ![d[^1]](v)\n");
        assert!(html.contains("a<sup><a href=\"#fn:1\">1</a></sup></th>"), "{html}");
        assert!(html.contains("b<sup><a href=\"#fn:2\">2</a></sup>"), "{html}");
        assert!(html.contains("<a href=\"u\">c<sup>1</sup></a> <img src=\"v\" alt=\"d\">"), "{html}");
        // The second one with the same name has no way back; `%` and quotes in a name.
        let html = page("a[^x%\"]\n\n[^x%\"]: b\n[^x%\"]: c\n");
        assert_eq!((html.matches("data-back").count(), html.matches("#fn:x%25&quot;").count()), (1, 1), "{html}");
        // The parser gives no numbers to references in the second one, and leaves their names as they are.
        for again in ["2", " 2"] {
            let html = page(&format!("a[^1] x[^2]\n\n[^1]: b\n\n[^1]: c[^{again}]\n\n[^2]: z\n"));
            assert_eq!((html.matches("<sup>0").count(), html.matches("\">0</a>").count()), (0, 0), "{html}");
            assert!(html.contains("\">2</a></sup></p>\n</div>") && html.contains("<sup>2</sup> z"), "{html}");
        }
        let html = page("a[^1] x[^Straße]\n\n[^1]: b\n[^1]: c[^STRASSE]\n\n[^Straße]: z\n");
        assert!(
            html.contains("c<sup><a href=\"#fn:STRASSE\">2</a></sup>") && html.contains("<sup>2</sup> z"),
            "{html}"
        );
        // Only the second one has a reference to it: there is no number at all.
        let html = page("a[^1]\n\n[^1]: b\n[^1]: c[^Z]\n\n[^z]: d\n");
        assert!(html.contains("c<sup><a href=\"#fn:Z\">Z</a></sup>") && html.contains("<sup>z</sup> d"), "{html}");
        let deep = page(&("[^1]: ".repeat(700) + "a[^1]\n"));
        assert_eq!(deep.matches("<div").count(), deep.matches("</div>").count());
    }

    /// Only the sections with other numbers change when a footnote comes before the others, and lines go in their order.
    #[test]
    fn a_new_footnote_changes_only_the_numbers() {
        let text = "one\n\na[^a]\n\n[^a]: A\n\nplain\n\nb[^b]\n\n[^b]: B\n\n[^z]: Z\n\nlast\n";
        let (old, new) = (render(text), render(&format!("n[^b]\n\n{text}")));
        let same: Vec<bool> = old.iter().zip(&new[1..]).map(|(a, b)| a.hash == b.hash).collect();
        assert_eq!(same, [true, false, false, true, false, false, true, true]);
        assert_eq!(old.iter().map(|s| s.line).collect::<Vec<_>>(), [0, 2, 4, 6, 8, 10, 12, 14]);
        // One more in the end changes nothing above.
        let more = render(&format!("{text}\nc[^c]\n\n[^c]: C\n"));
        assert_eq!(more[..old.len()], old[..]);
    }

    #[test]
    fn check_boxes_in_footnotes() {
        let html = page("a[^имя]\n\n[^имя]: - [ ] b\n    - [x] c\n");
        assert!(html.contains("<zn-check at=\"0 11\"></zn-check> b"), "{html}");
        assert!(html.contains("<zn-check done at=\"1 7\"></zn-check> c"), "{html}");
    }

    #[test]
    fn headings_with_names() {
        assert_eq!(page("### a **b** {#c}\n"), "<h3 data-l=\"0\">a <strong>b</strong></h3>\n");
        assert_eq!(page("a {#s}\n===\n"), "<h1 data-l=\"0\" data-n=\"2\">a</h1>\n");
        assert_eq!(page("# D {#d} #\n"), "<h1 data-l=\"0\">D</h1>\n");
        assert_eq!(
            page("## Настройка {a=b}\n\na {#b}\n"),
            "<h2 data-l=\"0\">Настройка {a=b}</h2>\n<p data-l=\"0\">a {#b}</p>\n"
        );
    }

    #[test]
    fn empty_document() {
        assert!(render("").is_empty());
        assert!(render("\n\n").is_empty());
    }
}
